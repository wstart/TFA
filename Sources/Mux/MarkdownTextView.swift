import AppKit
import SwiftUI

// MARK: - 块级与行内 GFM AST（零第三方依赖，可单测）

enum PaperMarkdownAlign: Equatable, Sendable {
    case leading
    case center
    case trailing

    var horizontalAlignment: HorizontalAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }

    var textAlignment: TextAlignment {
        switch self {
        case .leading: return .leading
        case .center: return .center
        case .trailing: return .trailing
        }
    }
}

struct PaperMarkdownListItem: Equatable, Sendable {
    var text: String
    var indent: Int = 0
    var ordinal: Int? = nil
    var checked: Bool? = nil
}

enum PaperMarkdownBlock: Equatable, Sendable {
    case heading(level: Int, text: String)
    case paragraph(String)
    case bulletList([PaperMarkdownListItem])
    case orderedList([PaperMarkdownListItem])
    case blockquote([PaperMarkdownBlock])
    case codeBlock(language: String?, code: String)
    case table(headers: [String], alignments: [PaperMarkdownAlign], rows: [[String]])
    case thematicBreak
}

/// 面向 TFA 纸面工作台的轻量 GFM 块级解析器（内置 64 条有界 LRU 记忆化缓存，避免滚动与重绘逐帧重复解析）。
enum PaperMarkdownParser {
    static let maxCacheEntries = 64
    private static let cacheLock = NSLock()
    private static var parseCache: [String: [PaperMarkdownBlock]] = [:]
    private static var parseCacheOrder: [String] = []
    private static var _cacheHitCount: Int = 0
    private static var _cacheMissCount: Int = 0

    static var cacheHitCount: Int {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return _cacheHitCount
    }

    static var cacheMissCount: Int {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        return _cacheMissCount
    }

    static func clearCache() {
        cacheLock.lock()
        parseCache.removeAll(keepingCapacity: false)
        parseCacheOrder.removeAll(keepingCapacity: false)
        _cacheHitCount = 0
        _cacheMissCount = 0
        cacheLock.unlock()
    }

    static func parse(_ raw: String) -> [PaperMarkdownBlock] {
        guard !raw.isEmpty else { return [] }

        cacheLock.lock()
        if let cached = parseCache[raw] {
            _cacheHitCount &+= 1
            if parseCacheOrder.last != raw, let idx = parseCacheOrder.firstIndex(of: raw) {
                parseCacheOrder.remove(at: idx)
                parseCacheOrder.append(raw)
            }
            cacheLock.unlock()
            return cached
        }
        cacheLock.unlock()

        let blocks = parseUncached(raw)

        cacheLock.lock()
        _cacheMissCount &+= 1
        if parseCache[raw] == nil, parseCacheOrder.count >= maxCacheEntries, let oldest = parseCacheOrder.first {
            parseCacheOrder.removeFirst()
            parseCache.removeValue(forKey: oldest)
        }
        parseCache[raw] = blocks
        if let idx = parseCacheOrder.firstIndex(of: raw) {
            parseCacheOrder.remove(at: idx)
        }
        parseCacheOrder.append(raw)
        cacheLock.unlock()

        return blocks
    }

    private static func parseUncached(_ raw: String) -> [PaperMarkdownBlock] {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.components(separatedBy: "\n")
        var blocks: [PaperMarkdownBlock] = []
        var i = 0

        while i < lines.count {
            let line = lines[i]
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.isEmpty {
                i += 1
                continue
            }

            // 1. 围栏代码块（``` 或 ~~~）
            if let fence = parseFenceOpen(line) {
                var codeLines: [String] = []
                i += 1
                while i < lines.count {
                    if isFenceClose(lines[i], marker: fence.marker, minCount: fence.count) {
                        i += 1
                        break
                    }
                    codeLines.append(lines[i])
                    i += 1
                }
                blocks.append(.codeBlock(language: fence.language, code: codeLines.joined(separator: "\n")))
                continue
            }

            // 2. 水平分割线（--- / *** / ___）
            if isThematicBreak(trimmed) {
                blocks.append(.thematicBreak)
                i += 1
                continue
            }

            // 3. 标题（# ~ ####，更多 # 钳位到 4 级）
            if let heading = parseHeading(line) {
                blocks.append(.heading(level: heading.level, text: heading.text))
                i += 1
                continue
            }

            // 4. 引用块（>）
            if isBlockquoteLine(line) {
                var quoteLines: [String] = []
                while i < lines.count, isBlockquoteLine(lines[i]) {
                    quoteLines.append(stripBlockquotePrefix(lines[i]))
                    i += 1
                }
                let inner = parseUncached(quoteLines.joined(separator: "\n"))
                blocks.append(.blockquote(inner.isEmpty ? [.paragraph(quoteLines.joined(separator: "\n"))] : inner))
                continue
            }

            // 5. GFM 表格（表头行 + 分隔对齐行 + 若干数据行）
            if i + 1 < lines.count,
               let alignments = parseTableSeparator(lines[i + 1]),
               line.contains("|") {
                let rawHeaders = splitTableRow(line)
                if !rawHeaders.isEmpty {
                    let colCount = max(rawHeaders.count, alignments.count)
                    let headers = padRow(rawHeaders, to: colCount)
                    let normAligns = padAlignments(alignments, to: colCount)
                    var rows: [[String]] = []
                    i += 2
                    while i < lines.count {
                        let rowTrimmed = lines[i].trimmingCharacters(in: .whitespaces)
                        if rowTrimmed.isEmpty || !lines[i].contains("|")
                            || parseFenceOpen(lines[i]) != nil
                            || parseHeading(lines[i]) != nil
                            || isBlockquoteLine(lines[i])
                            || isThematicBreak(rowTrimmed) {
                            break
                        }
                        rows.append(padRow(splitTableRow(lines[i]), to: colCount))
                        i += 1
                    }
                    blocks.append(.table(headers: headers, alignments: normAligns, rows: rows))
                    continue
                }
            }

            // 6. 无序列表 / 任务列表（- / * / +）
            if parseBulletItem(line) != nil {
                var items: [PaperMarkdownListItem] = []
                while i < lines.count {
                    if let item = parseBulletItem(lines[i]) {
                        items.append(item)
                        i += 1
                    } else if let cont = listContinuationLine(lines[i]), !items.isEmpty {
                        items[items.count - 1].text += "\n" + cont
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.bulletList(items))
                continue
            }

            // 7. 有序列表（1. / 2.）
            if parseOrderedItem(line) != nil {
                var items: [PaperMarkdownListItem] = []
                while i < lines.count {
                    if let item = parseOrderedItem(lines[i]) {
                        items.append(item)
                        i += 1
                    } else if let cont = listContinuationLine(lines[i]), !items.isEmpty {
                        items[items.count - 1].text += "\n" + cont
                        i += 1
                    } else {
                        break
                    }
                }
                blocks.append(.orderedList(items))
                continue
            }

            // 8. 普通段落（遇到空行或其他块级起始符终止）
            var paraLines: [String] = []
            while i < lines.count {
                let cur = lines[i]
                let curTrimmed = cur.trimmingCharacters(in: .whitespaces)
                if curTrimmed.isEmpty { break }
                if !paraLines.isEmpty {
                    if parseFenceOpen(cur) != nil
                        || isThematicBreak(curTrimmed)
                        || parseHeading(cur) != nil
                        || isBlockquoteLine(cur)
                        || parseBulletItem(cur) != nil
                        || parseOrderedItem(cur) != nil {
                        break
                    }
                    if i + 1 < lines.count, cur.contains("|"), parseTableSeparator(lines[i + 1]) != nil {
                        break
                    }
                }
                paraLines.append(cur)
                i += 1
            }
            if !paraLines.isEmpty {
                blocks.append(.paragraph(paraLines.joined(separator: "\n")))
            }
        }

        return blocks
    }

    /// 检测文本是否包含需要富文本渲染的常见 Markdown 语法。
    static func containsMarkdownSyntax(_ text: String) -> Bool {
        if text.contains("```") || text.contains("**") || text.contains("~~") || text.contains("`") {
            return true
        }
        if text.contains("](") || text.range(of: #"<br\s*/?>"#, options: [.regularExpression, .caseInsensitive]) != nil {
            return true
        }
        let blocks = parse(text)
        for block in blocks {
            switch block {
            case .paragraph: continue
            default: return true
            }
        }
        return false
    }

    // MARK: - Block helpers

    private struct FenceInfo {
        let marker: Character
        let count: Int
        let language: String?
    }

    private static func parseFenceOpen(_ line: String) -> FenceInfo? {
        let trimmed = dropUpTo3Spaces(line)
        guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
        let count = trimmed.prefix(while: { $0 == first }).count
        guard count >= 3 else { return nil }
        let rest = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
        // 反引号围栏的 info string 不能再包含反引号（避免误判行内 ``code``）
        if first == "`" && rest.contains("`") { return nil }
        let lang = rest.split(whereSeparator: { $0.isWhitespace }).first.map(String.init)
        return FenceInfo(marker: first, count: count, language: (lang?.isEmpty == false) ? lang : nil)
    }

    private static func isFenceClose(_ line: String, marker: Character, minCount: Int) -> Bool {
        let trimmed = dropUpTo3Spaces(line).trimmingCharacters(in: .whitespaces)
        guard trimmed.count >= minCount else { return false }
        return trimmed.allSatisfy { $0 == marker }
    }

    private static func isThematicBreak(_ trimmed: String) -> Bool {
        let noSpaces = trimmed.filter { !$0.isWhitespace }
        guard noSpaces.count >= 3, let first = noSpaces.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return noSpaces.allSatisfy { $0 == first }
    }

    private static func parseHeading(_ line: String) -> (level: Int, text: String)? {
        let trimmed = dropUpTo3Spaces(line)
        let hashes = trimmed.prefix(while: { $0 == "#" }).count
        guard hashes >= 1, hashes <= 6 else { return nil }
        let after = trimmed.dropFirst(hashes)
        guard let firstAfter = after.first, firstAfter == " " || firstAfter == "\t" else { return nil }
        var title = String(after).trimmingCharacters(in: .whitespaces)
        // 去掉可选尾随 ###
        while title.hasSuffix("#") {
            let stripped = title.dropLast()
            if stripped.isEmpty || stripped.last == " " || stripped.last == "#" {
                title = String(stripped).trimmingCharacters(in: .whitespaces)
            } else {
                break
            }
        }
        guard !title.isEmpty else { return nil }
        return (min(hashes, 4), title)
    }

    private static func isBlockquoteLine(_ line: String) -> Bool {
        dropUpTo3Spaces(line).hasPrefix(">")
    }

    private static func stripBlockquotePrefix(_ line: String) -> String {
        let trimmed = dropUpTo3Spaces(line)
        guard trimmed.hasPrefix(">") else { return line }
        var rest = trimmed.dropFirst()
        if rest.first == " " { rest = rest.dropFirst() }
        return String(rest)
    }

    private static func parseBulletItem(_ line: String) -> PaperMarkdownListItem? {
        let (indentSpaces, rest) = splitLeadingIndent(line)
        guard let marker = rest.first, marker == "-" || marker == "*" || marker == "+" else { return nil }
        let afterMarker = rest.dropFirst()
        guard let ws = afterMarker.first, ws == " " || ws == "\t" else { return nil }
        var body = String(afterMarker.dropFirst()).trimmingCharacters(in: .whitespaces)
        var checked: Bool? = nil
        if body.hasPrefix("[x] ") || body.hasPrefix("[X] ") {
            checked = true
            body = String(body.dropFirst(4))
        } else if body.hasPrefix("[ ] ") {
            checked = false
            body = String(body.dropFirst(4))
        } else if body == "[x]" || body == "[X]" {
            checked = true
            body = ""
        } else if body == "[ ]" {
            checked = false
            body = ""
        }
        let level = min(3, indentSpaces / 2)
        return PaperMarkdownListItem(text: body, indent: level, ordinal: nil, checked: checked)
    }

    private static func parseOrderedItem(_ line: String) -> PaperMarkdownListItem? {
        let (indentSpaces, rest) = splitLeadingIndent(line)
        let digits = rest.prefix(while: { $0.isNumber })
        guard !digits.isEmpty, digits.count <= 4, let ord = Int(digits) else { return nil }
        let afterDigits = rest.dropFirst(digits.count)
        guard afterDigits.first == "." else { return nil }
        let afterDot = afterDigits.dropFirst()
        guard let ws = afterDot.first, ws == " " || ws == "\t" else { return nil }
        let body = String(afterDot.dropFirst()).trimmingCharacters(in: .whitespaces)
        let level = min(3, indentSpaces / 2)
        return PaperMarkdownListItem(text: body, indent: level, ordinal: ord, checked: nil)
    }

    private static func listContinuationLine(_ line: String) -> String? {
        let (indentSpaces, rest) = splitLeadingIndent(line)
        guard indentSpaces >= 2 else { return nil }
        let trimmed = rest.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        if parseFenceOpen(line) != nil || parseHeading(line) != nil || isBlockquoteLine(line) || isThematicBreak(trimmed) {
            return nil
        }
        return trimmed
    }

    private static func parseTableSeparator(_ line: String) -> [PaperMarkdownAlign]? {
        let trimmed = line.trimmingCharacters(in: .whitespaces)
        guard trimmed.contains("-"), trimmed.contains("|") else { return nil }
        let cells = splitTableRow(trimmed)
        guard !cells.isEmpty else { return nil }
        var aligns: [PaperMarkdownAlign] = []
        for rawCell in cells {
            let c = rawCell.trimmingCharacters(in: .whitespaces)
            guard !c.isEmpty else { return nil }
            let leftColon = c.hasPrefix(":")
            let rightColon = c.hasSuffix(":")
            var inner = Substring(c)
            if leftColon { inner = inner.dropFirst() }
            if rightColon && !inner.isEmpty { inner = inner.dropLast() }
            guard inner.count >= 1, inner.allSatisfy({ $0 == "-" }) else { return nil }
            if leftColon && rightColon {
                aligns.append(.center)
            } else if rightColon {
                aligns.append(.trailing)
            } else {
                aligns.append(.leading)
            }
        }
        return aligns
    }

    private static func splitTableRow(_ line: String) -> [String] {
        var s = line.trimmingCharacters(in: .whitespaces)
        if s.hasPrefix("|") { s.removeFirst() }
        if s.hasSuffix("|") && !s.hasSuffix("\\|") { s.removeLast() }

        let chars = Array(s)
        var cells: [String] = []
        var current = ""
        var inCode = false
        var idx = 0

        while idx < chars.count {
            let ch = chars[idx]
            // 仅将表格单元格内的 `\|` 解转义为字面竖线 `|`，其余 `\*` / `\[` 等留给行内解析器
            if ch == "\\", idx + 1 < chars.count {
                let next = chars[idx + 1]
                if next == "|" || next == "\\" {
                    current.append(next)
                } else {
                    current.append("\\")
                    current.append(next)
                }
                idx += 2
                continue
            }
            if ch == "`" {
                inCode.toggle()
                current.append(ch)
                idx += 1
                continue
            }
            if ch == "|" && !inCode {
                cells.append(current.trimmingCharacters(in: .whitespaces))
                current = ""
            } else {
                current.append(ch)
            }
            idx += 1
        }
        cells.append(current.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func padRow(_ row: [String], to count: Int) -> [String] {
        if row.count == count { return row }
        if row.count > count { return Array(row.prefix(count)) }
        return row + Array(repeating: "", count: count - row.count)
    }

    private static func padAlignments(_ aligns: [PaperMarkdownAlign], to count: Int) -> [PaperMarkdownAlign] {
        if aligns.count == count { return aligns }
        if aligns.count > count { return Array(aligns.prefix(count)) }
        return aligns + Array(repeating: .leading, count: count - aligns.count)
    }

    private static func dropUpTo3Spaces(_ line: String) -> Substring {
        var idx = line.startIndex
        var dropped = 0
        while idx < line.endIndex && dropped < 3 && line[idx] == " " {
            idx = line.index(after: idx)
            dropped += 1
        }
        return line[idx...]
    }

    private static func splitLeadingIndent(_ line: String) -> (spaces: Int, rest: Substring) {
        var spaces = 0
        var idx = line.startIndex
        while idx < line.endIndex {
            let ch = line[idx]
            if ch == " " {
                spaces += 1
                idx = line.index(after: idx)
            } else if ch == "\t" {
                spaces += 2
                idx = line.index(after: idx)
            } else {
                break
            }
        }
        return (spaces, line[idx...])
    }
}

// MARK: - 纯文本去噪器（供 1~2 行小卡片 / 列表行 / 折叠预览使用）

enum MarkdownPlainText {
    /// 将原始 Markdown 清洗为干净的单行可读纯文本（去除 `#`、`**`、`*`、`~~`、`` ` ``、代码块围栏、表格竖线与链接 URL）。
    /// 对不含 Markdown 语法的普通文本保持原样不变。
    static func strip(_ raw: String) -> String {
        let multiline = stripMultiline(raw, keepListBullets: false)
        let lines = multiline
            .components(separatedBy: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return collapseInlineSpaces(lines.joined(separator: " "))
    }

    /// 多行清洗：保留有效换行并折叠连续空行；剥离 Markdown 语法噪点。
    /// `keepListBullets` 为 `true` 时保留无序列表行首的 `- `（兼容多行折叠预览）。
    static func stripMultiline(_ raw: String, keepListBullets: Bool = false) -> String {
        let normalized = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !normalized.isEmpty else { return "" }

        let lines = normalized.components(separatedBy: "\n")
        var out: [String] = []
        var inCodeBlock = false
        var codeFenceMarker: Character = "`"
        var codeFenceMin = 3

        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if trimmed.isEmpty { continue }

            // 围栏开闭行直接跳过
            if !inCodeBlock {
                if let first = trimmed.first, first == "`" || first == "~" {
                    let count = trimmed.prefix(while: { $0 == first }).count
                    let rest = String(trimmed.dropFirst(count))
                    if count >= 3 && !(first == "`" && rest.contains("`")) {
                        inCodeBlock = true
                        codeFenceMarker = first
                        codeFenceMin = count
                        continue
                    }
                }
            } else {
                if trimmed.count >= codeFenceMin && trimmed.allSatisfy({ $0 == codeFenceMarker }) {
                    inCodeBlock = false
                    continue
                }
                // 代码块正文原样保留（去掉多余首尾空白）
                out.append(trimmed)
                continue
            }

            // 跳过水平分割线与表格分隔行
            if isPlainThematicBreak(trimmed) || isPlainTableSeparator(trimmed) {
                continue
            }

            var cleaned = trimmed

            // 剥离引用前缀 `> `
            while cleaned.hasPrefix(">") {
                cleaned.removeFirst()
                cleaned = cleaned.trimmingCharacters(in: .whitespaces)
            }

            // 剥离标题 `# `
            let hashCount = cleaned.prefix(while: { $0 == "#" }).count
            if hashCount >= 1, hashCount <= 6 {
                let after = cleaned.dropFirst(hashCount)
                if after.first == " " || after.first == "\t" {
                    cleaned = String(after).trimmingCharacters(in: .whitespaces)
                }
            }

            // 表格行 `| a | b |` → `a · b`
            if cleaned.contains("|"), (cleaned.hasPrefix("|") || cleaned.hasSuffix("|") || cleaned.filter({ $0 == "|" }).count >= 2) {
                var rowStr = cleaned
                if rowStr.hasPrefix("|") { rowStr.removeFirst() }
                if rowStr.hasSuffix("|") { rowStr.removeLast() }
                let cells = rowStr
                    .components(separatedBy: "|")
                    .map { stripInline($0.trimmingCharacters(in: .whitespaces)) }
                    .filter { !$0.isEmpty }
                if !cells.isEmpty {
                    out.append(cells.joined(separator: " · "))
                }
                continue
            }

            // 处理无序列表前缀
            var preservedBullet = ""
            if cleaned.hasPrefix("- ") || cleaned.hasPrefix("* ") || cleaned.hasPrefix("+ ") {
                let rest = String(cleaned.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                if rest.hasPrefix("[x] ") || rest.hasPrefix("[X] ") {
                    cleaned = String(rest.dropFirst(4))
                    if keepListBullets { preservedBullet = "- " }
                } else if rest.hasPrefix("[ ] ") {
                    cleaned = String(rest.dropFirst(4))
                    if keepListBullets { preservedBullet = "- " }
                } else {
                    cleaned = rest
                    if keepListBullets { preservedBullet = "- " }
                }
            } else if !keepListBullets {
                // 单行紧凑预览时也剥离有序列表前缀 `1. `
                let digits = cleaned.prefix(while: { $0.isNumber })
                if !digits.isEmpty, digits.count <= 4 {
                    let afterDigits = cleaned.dropFirst(digits.count)
                    if afterDigits.hasPrefix(". ") {
                        cleaned = String(afterDigits.dropFirst(2)).trimmingCharacters(in: .whitespaces)
                    }
                }
            }

            cleaned = stripInline(cleaned)
            if !cleaned.isEmpty {
                out.append(preservedBullet + cleaned)
            }
        }

        return out.joined(separator: "\n")
    }

    /// 仅剥离行内 Markdown 语法（`` `code` ``、`**bold**`、`*italic*`、`~~del~~`、`[text](url)`、`![alt](url)`、`<br>`）。
    static func stripInline(_ input: String) -> String {
        guard input.contains("`") || input.contains("*") || input.contains("~")
                || input.contains("_") || input.contains("[") || input.contains("\\")
                || input.contains("<") else {
            return input
        }
        let chars = Array(input)
        var result = ""
        result.reserveCapacity(chars.count)
        var i = 0

        while i < chars.count {
            let c = chars[i]

            // 转义字符
            if c == "\\", i + 1 < chars.count, isEscapableMarkdownChar(chars[i + 1]) {
                result.append(chars[i + 1])
                i += 2
                continue
            }

            // 行内代码 `...`
            if c == "`" {
                var tickCount = 0
                while i + tickCount < chars.count && chars[i + tickCount] == "`" { tickCount += 1 }
                if let close = findClosingRun(chars, from: i + tickCount, char: "`", count: tickCount) {
                    let inner = String(chars[(i + tickCount)..<close])
                    result.append(inner)
                    i = close + tickCount
                    continue
                }
            }

            // GFM 表格与段落常用的 <br> / <br/> / <br /> 换行标签
            if c == "<", let nextIdx = matchHTMLBreakTag(chars, at: i) {
                result.append(" ")
                i = nextIdx
                continue
            }

            // 图片 ![alt](url) 或链接 [label](url)
            if (c == "!" && i + 1 < chars.count && chars[i + 1] == "[") || c == "[" {
                let startBracket = c == "!" ? i + 1 : i
                if let parsed = parseBracketLink(chars, openBracket: startBracket) {
                    result.append(stripInline(parsed.label))
                    i = parsed.nextIndex
                    continue
                }
            }

            // **bold** / __bold__
            if (c == "*" || c == "_"), i + 1 < chars.count, chars[i + 1] == c {
                if let close = findClosingRun(chars, from: i + 2, char: c, count: 2) {
                    let inner = String(chars[(i + 2)..<close])
                    if !inner.isEmpty {
                        result.append(stripInline(inner))
                        i = close + 2
                        continue
                    }
                }
            }

            // ~~strike~~
            if c == "~", i + 1 < chars.count, chars[i + 1] == "~" {
                if let close = findClosingRun(chars, from: i + 2, char: "~", count: 2) {
                    let inner = String(chars[(i + 2)..<close])
                    if !inner.isEmpty {
                        result.append(stripInline(inner))
                        i = close + 2
                        continue
                    }
                }
            }

            // *italic* / _italic_（避免破坏 snake_case_name）
            if c == "*" || (c == "_" && isItalicBoundary(chars, at: i, isOpen: true)) {
                if let close = findSingleDelimiterClose(chars, from: i + 1, char: c) {
                    let inner = String(chars[(i + 1)..<close])
                    if !inner.isEmpty, !(c == "_" && !isItalicBoundary(chars, at: close, isOpen: false)) {
                        result.append(stripInline(inner))
                        i = close + 1
                        continue
                    }
                }
            }

            result.append(c)
            i += 1
        }
        return result
    }

    private static func isPlainThematicBreak(_ trimmed: String) -> Bool {
        let noSpaces = trimmed.filter { !$0.isWhitespace }
        guard noSpaces.count >= 3, let first = noSpaces.first, first == "-" || first == "*" || first == "_" else {
            return false
        }
        return noSpaces.allSatisfy { $0 == first }
    }

    private static func isPlainTableSeparator(_ trimmed: String) -> Bool {
        guard trimmed.contains("-"), trimmed.contains("|") else { return false }
        let stripped = trimmed.filter { !$0.isWhitespace }
        return stripped.allSatisfy { $0 == "|" || $0 == "-" || $0 == ":" }
    }

    private static func collapseInlineSpaces(_ s: String) -> String {
        var out = ""
        out.reserveCapacity(s.count)
        var lastWasSpace = false
        for ch in s {
            if ch == " " || ch == "\t" {
                if !lastWasSpace { out.append(" ") }
                lastWasSpace = true
            } else {
                out.append(ch)
                lastWasSpace = false
            }
        }
        return out.trimmingCharacters(in: .whitespaces)
    }
}

// MARK: - 行内解析工具（Shared between MarkdownPlainText & PaperMarkdownInline）

private func isEscapableMarkdownChar(_ c: Character) -> Bool {
    switch c {
    case "\\", "`", "*", "_", "{", "}", "[", "]", "(", ")", "#", "+", "-", ".", "!", "|", "~":
        return true
    default:
        return false
    }
}

/// 识别非代码区间内的 `<br>`、`<br/>`、`<br />`（不区分大小写），返回标签结束后的下一个字符索引。
private func matchHTMLBreakTag(_ chars: [Character], at start: Int) -> Int? {
    guard start + 3 < chars.count, chars[start] == "<" else { return nil }
    let b = chars[start + 1]
    let r = chars[start + 2]
    guard (b == "b" || b == "B"), (r == "r" || r == "R") else { return nil }
    var idx = start + 3
    while idx < chars.count && (chars[idx] == " " || chars[idx] == "\t") { idx += 1 }
    if idx < chars.count && chars[idx] == "/" {
        idx += 1
        while idx < chars.count && (chars[idx] == " " || chars[idx] == "\t") { idx += 1 }
    }
    guard idx < chars.count, chars[idx] == ">" else { return nil }
    return idx + 1
}

/// 线程安全的本地文件路径存在性探测缓存（上限 512 条，TTL 10 秒），并在主线程主动跳过 `/Volumes/` 与 `/Network/` 挂载点以避免 SMB/NFS 卡死 UI。
enum LocalPathProbeCache {
    static let maxEntries = 512
    static let ttlSeconds: TimeInterval = 10.0

    private struct Entry {
        let exists: Bool
        let url: URL?
        let expiresAt: TimeInterval
    }

    private static let lock = NSLock()
    private static var entries: [String: Entry] = [:]
    private static var order: [String] = []
    private static var _hitCount: Int = 0
    private static var _missCount: Int = 0
    private static var _probeCount: Int = 0
    private static var _skippedMountCount: Int = 0

    static var hitCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _hitCount
    }

    static var missCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _missCount
    }

    static var probeCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _probeCount
    }

    static var skippedMountCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _skippedMountCount
    }

    static func clearCache() {
        lock.lock()
        entries.removeAll(keepingCapacity: false)
        order.removeAll(keepingCapacity: false)
        _hitCount = 0
        _missCount = 0
        _probeCount = 0
        _skippedMountCount = 0
        lock.unlock()
    }

    static func isNetworkMountPath(_ path: String) -> Bool {
        path.hasPrefix("/Volumes/") || path == "/Volumes" || path.hasPrefix("/Network/") || path == "/Network"
    }

    static func existingFileURL(
        for rawCode: String,
        now: TimeInterval = ProcessInfo.processInfo.systemUptime
    ) -> URL? {
        let trimmed = rawCode.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, !trimmed.contains("\n"), !trimmed.contains("\0") else { return nil }

        // 主线程严禁同步探测网络挂载点（防止 SMB/NFS 断连导致 UI 假死）
        if Thread.isMainThread && isNetworkMountPath(trimmed) {
            lock.lock()
            _skippedMountCount &+= 1
            lock.unlock()
            return nil
        }

        let allowedPrefixes = [
            "/Users/",
            "/Volumes/",
            "/Network/",
            "/tmp/",
            "/private/tmp/",
            "/var/folders/",
            "/private/var/folders/",
            "~/",
        ]
        guard allowedPrefixes.contains(where: { trimmed.hasPrefix($0) }) else { return nil }

        let expanded: String
        if trimmed.hasPrefix("~/") {
            let home = FileManager.default.homeDirectoryForCurrentUser.path
            expanded = home + String(trimmed.dropFirst(1))
        } else {
            expanded = (trimmed as NSString).expandingTildeInPath
        }

        if Thread.isMainThread && isNetworkMountPath(expanded) {
            lock.lock()
            _skippedMountCount &+= 1
            lock.unlock()
            return nil
        }

        lock.lock()
        if let cached = entries[expanded] {
            if now < cached.expiresAt {
                _hitCount &+= 1
                if order.last != expanded, let idx = order.firstIndex(of: expanded) {
                    order.remove(at: idx)
                    order.append(expanded)
                }
                lock.unlock()
                return cached.exists ? cached.url : nil
            } else {
                entries.removeValue(forKey: expanded)
                if let idx = order.firstIndex(of: expanded) {
                    order.remove(at: idx)
                }
            }
        }
        lock.unlock()

        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: expanded, isDirectory: &isDir)
        let resolvedURL = exists ? URL(fileURLWithPath: expanded, isDirectory: isDir.boolValue) : nil

        lock.lock()
        _probeCount &+= 1
        _missCount &+= 1
        if entries[expanded] == nil, order.count >= maxEntries {
            // 优先清理已过期项；若均未过期则淘汰最早写入项
            var evicted = false
            for idx in order.indices {
                let candidateKey = order[idx]
                if let entry = entries[candidateKey], now >= entry.expiresAt {
                    order.remove(at: idx)
                    entries.removeValue(forKey: candidateKey)
                    evicted = true
                    break
                }
            }
            if !evicted, let oldest = order.first {
                order.removeFirst()
                entries.removeValue(forKey: oldest)
            }
        }
        entries[expanded] = Entry(exists: exists, url: resolvedURL, expiresAt: now + ttlSeconds)
        if let idx = order.firstIndex(of: expanded) {
            order.remove(at: idx)
        }
        order.append(expanded)
        lock.unlock()

        return resolvedURL
    }
}

/// 若行内代码内容是本机真实存在的绝对路径或 `~/...` 路径，返回对应的本地 `file://` URL 以支持一键打开。
private func existingLocalFileURL(for rawCode: String) -> URL? {
    LocalPathProbeCache.existingFileURL(for: rawCode)
}

/// 为本机真实存在的路径生成易读展示文案：表格内长路径缩略为 `文件名 ↗`，正文里将 `/Users/<me>` 折叠为 `~`。
private func displayLocalPathLabel(_ rawCode: String, compact: Bool) -> String {
    var trimmed = rawCode.trimmingCharacters(in: .whitespaces)
    let hasTrailingSlash = trimmed.count > 1 && trimmed.hasSuffix("/")
    if hasTrailingSlash { trimmed.removeLast() }
    if compact && trimmed.count > 28 {
        let base = (trimmed as NSString).lastPathComponent
        if !base.isEmpty {
            return hasTrailingSlash ? "\(base)/ ↗" : "\(base) ↗"
        }
    }
    let home = FileManager.default.homeDirectoryForCurrentUser.path
    if !home.isEmpty && trimmed.hasPrefix(home + "/") {
        let rel = String(trimmed.dropFirst(home.count))
        return "~" + rel + (hasTrailingSlash ? "/ ↗" : " ↗")
    }
    return rawCode + " ↗"
}

/// 识别裸 `http://` 或 `https://` URL，返回 `(urlString, nextIndex)`。
private func matchBareHTTPURL(_ chars: [Character], at start: Int) -> (url: String, nextIndex: Int)? {
    let rem = chars.count - start
    guard rem > 8 else { return nil }
    let prefix7 = String(chars[start..<min(chars.count, start + 7)]).lowercased()
    let prefix8 = String(chars[start..<min(chars.count, start + 8)]).lowercased()
    guard prefix8 == "https://" || prefix7 == "http://" else { return nil }
    if start > 0 {
        let prev = chars[start - 1]
        if prev.isLetter || prev.isNumber || prev == "/" || prev == "]" || prev == "(" {
            return nil
        }
    }
    var end = start
    while end < chars.count {
        let ch = chars[end]
        if ch.isWhitespace || ch == "<" || ch == ">" || ch == "\"" || ch == "'" || ch == "`"
            || ch == "）" || ch == "】" || ch == "」" || ch == "》" || ch == "]" {
            break
        }
        end += 1
    }
    while end > start {
        let tail = chars[end - 1]
        if tail == "." || tail == "," || tail == ";" || tail == ":" || tail == "!" || tail == "?"
            || tail == ")" || tail == "，" || tail == "。" || tail == "；" || tail == "：" {
            end -= 1
        } else {
            break
        }
    }
    let raw = String(chars[start..<end])
    guard raw.count > 8 else { return nil }
    return (raw, end)
}

private func isWordChar(_ c: Character) -> Bool {
    c.isLetter || c.isNumber
}

private func isItalicBoundary(_ chars: [Character], at index: Int, isOpen: Bool) -> Bool {
    if isOpen {
        let prevIsWord = index > 0 && isWordChar(chars[index - 1])
        let nextIsSpace = index + 1 >= chars.count || chars[index + 1].isWhitespace
        return !prevIsWord && !nextIsSpace
    } else {
        let prevIsSpace = index == 0 || chars[index - 1].isWhitespace
        let nextIsWord = index + 1 < chars.count && isWordChar(chars[index + 1])
        return !prevIsSpace && !nextIsWord
    }
}

private func findClosingRun(_ chars: [Character], from start: Int, char: Character, count: Int) -> Int? {
    var i = start
    while i + count <= chars.count {
        if chars[i] == "\\", i + 1 < chars.count, char != "`" {
            i += 2
            continue
        }
        var matched = true
        for k in 0..<count {
            if chars[i + k] != char { matched = false; break }
        }
        if matched {
            // 确保不是更长的同字符序列（尤其是反引号）
            if char == "`" && i + count < chars.count && chars[i + count] == "`" {
                while i < chars.count && chars[i] == "`" { i += 1 }
                continue
            }
            return i
        }
        i += 1
    }
    return nil
}

private func findSingleDelimiterClose(_ chars: [Character], from start: Int, char: Character) -> Int? {
    var i = start
    while i < chars.count {
        if chars[i] == "\\", i + 1 < chars.count {
            i += 2
            continue
        }
        if chars[i] == char {
            // 跳过成对 ** / __
            if i + 1 < chars.count && chars[i + 1] == char {
                i += 2
                continue
            }
            if i > start && !chars[i - 1].isWhitespace {
                return i
            }
        }
        i += 1
    }
    return nil
}

private func parseBracketLink(_ chars: [Character], openBracket: Int) -> (label: String, url: String, nextIndex: Int)? {
    guard openBracket < chars.count, chars[openBracket] == "[" else { return nil }
    var i = openBracket + 1
    var depth = 1
    while i < chars.count && depth > 0 {
        if chars[i] == "\\", i + 1 < chars.count { i += 2; continue }
        if chars[i] == "[" { depth += 1 }
        else if chars[i] == "]" { depth -= 1 }
        if depth == 0 { break }
        i += 1
    }
    guard depth == 0, i + 1 < chars.count, chars[i + 1] == "(" else { return nil }
    let label = String(chars[(openBracket + 1)..<i])
    var j = i + 2
    var parenDepth = 1
    while j < chars.count && parenDepth > 0 {
        if chars[j] == "\\", j + 1 < chars.count { j += 2; continue }
        if chars[j] == "(" { parenDepth += 1 }
        else if chars[j] == ")" { parenDepth -= 1 }
        if parenDepth == 0 { break }
        j += 1
    }
    guard parenDepth == 0 else { return nil }
    let url = String(chars[(i + 2)..<j]).trimmingCharacters(in: .whitespaces)
    guard !url.isEmpty else { return nil }
    return (label, url, j + 1)
}

// MARK: - 纸面配色与行内富文本渲染

private struct PaperMarkdownPalette {
    let text: Color
    let strong: Color
    let secondary: Color
    let tertiary: Color
    let codeText: Color
    let codeBg: Color
    let codeBlockBg: Color
    let border: Color
    let tableHeaderBg: Color
    let quoteRail: Color
    let link: Color

    static func make(onDarkBanner: Bool, foregroundOverride: Color?) -> PaperMarkdownPalette {
        if onDarkBanner {
            let body = foregroundOverride ?? Color(.sRGB, red: 0.855, green: 0.871, blue: 0.898, opacity: 1)
            return PaperMarkdownPalette(
                text: body,
                strong: Color(.sRGB, red: 0.969, green: 0.973, blue: 0.980, opacity: 1),
                secondary: Color(.sRGB, red: 0.725, green: 0.750, blue: 0.795, opacity: 1),
                tertiary: Color(.sRGB, red: 0.620, green: 0.650, blue: 0.700, opacity: 1),
                codeText: Color(.sRGB, red: 0.955, green: 0.965, blue: 0.980, opacity: 1),
                codeBg: Color.white.opacity(0.11),
                codeBlockBg: Color.black.opacity(0.28),
                border: Color.white.opacity(0.18),
                tableHeaderBg: Color.white.opacity(0.08),
                quoteRail: Color(.sRGB, red: 0.941, green: 0.659, blue: 0.251, opacity: 0.65),
                link: Color(.sRGB, red: 0.680, green: 0.820, blue: 0.960, opacity: 1)
            )
        }
        let primary = foregroundOverride ?? Theme.textPrimary
        return PaperMarkdownPalette(
            text: primary,
            strong: foregroundOverride ?? Theme.textPrimary,
            secondary: Theme.textSecondary,
            tertiary: Theme.textTertiary,
            codeText: Theme.textPrimary,
            codeBg: Theme.surface2,
            codeBlockBg: Theme.chrome,
            border: Theme.border,
            tableHeaderBg: Theme.chrome,
            quoteRail: Theme.borderStrong,
            link: Theme.brand
        )
    }
}

private enum PaperMarkdownInline {
    private static let allowedLinkSchemes: Set<String> = ["http", "https", "mailto"]

    static func render(
        _ input: String,
        fontSize: CGFloat,
        baseWeight: Font.Weight = .regular,
        compactLocalPaths: Bool = false,
        palette: PaperMarkdownPalette
    ) -> AttributedString {
        buildAttributed(
            input,
            fontSize: fontSize,
            bold: baseWeight == .semibold || baseWeight == .bold,
            italic: false,
            strike: false,
            compactLocalPaths: compactLocalPaths,
            palette: palette
        )
    }

    private static func buildAttributed(
        _ input: String,
        fontSize: CGFloat,
        bold: Bool,
        italic: Bool,
        strike: Bool,
        compactLocalPaths: Bool,
        palette: PaperMarkdownPalette
    ) -> AttributedString {
        let chars = Array(input)
        var out = AttributedString()
        var plainBuffer = ""
        var i = 0

        func flushPlain() {
            guard !plainBuffer.isEmpty else { return }
            var seg = AttributedString(plainBuffer)
            seg.font = resolvedFont(size: fontSize, bold: bold, italic: italic)
            seg.foregroundColor = strike ? palette.secondary : (bold ? palette.strong : palette.text)
            if strike { seg.strikethroughStyle = .single }
            out.append(seg)
            plainBuffer = ""
        }

        while i < chars.count {
            let c = chars[i]

            // 转义字符
            if c == "\\", i + 1 < chars.count, isEscapableMarkdownChar(chars[i + 1]) {
                plainBuffer.append(chars[i + 1])
                i += 2
                continue
            }

            // 行内代码 `code`（若为本机真实存在的文件/目录路径，支持一键点击打开并在表格内缩略为清爽文件名）
            if c == "`" {
                var tickCount = 0
                while i + tickCount < chars.count && chars[i + tickCount] == "`" { tickCount += 1 }
                if let close = findClosingRun(chars, from: i + tickCount, char: "`", count: tickCount) {
                    let rawCode = String(chars[(i + tickCount)..<close])
                    flushPlain()
                    if let fileURL = existingLocalFileURL(for: rawCode) {
                        let shown = displayLocalPathLabel(rawCode, compact: compactLocalPaths)
                        var seg = AttributedString(" \(shown) ")
                        seg.font = .system(size: max(10.5, fontSize - 1.2), design: .monospaced)
                        seg.link = fileURL
                        seg.foregroundColor = palette.link
                        seg.backgroundColor = palette.codeBg
                        out.append(seg)
                    } else {
                        var seg = AttributedString(" \(rawCode) ")
                        seg.font = .system(size: max(10.5, fontSize - 1.2), design: .monospaced)
                        seg.foregroundColor = palette.codeText
                        seg.backgroundColor = palette.codeBg
                        out.append(seg)
                    }
                    i = close + tickCount
                    continue
                }
            }

            // GFM 表格单元格与行内常用的 <br> / <br/> / <br /> 换行
            if c == "<", let nextIdx = matchHTMLBreakTag(chars, at: i) {
                plainBuffer.append("\n")
                i = nextIdx
                continue
            }

            // 链接 [label](url)（仅放行 http/https/mailto）
            if c == "[", let parsed = parseBracketLink(chars, openBracket: i) {
                flushPlain()
                var seg = buildAttributed(
                    parsed.label,
                    fontSize: fontSize,
                    bold: bold,
                    italic: italic,
                    strike: strike,
                    compactLocalPaths: compactLocalPaths,
                    palette: palette
                )
                if let url = URL(string: parsed.url),
                   let scheme = url.scheme?.lowercased(),
                   allowedLinkSchemes.contains(scheme) {
                    seg.link = url
                    seg.foregroundColor = palette.link
                    seg.underlineStyle = .single
                }
                out.append(seg)
                i = parsed.nextIndex
                continue
            }

            // 裸 http(s):// 自动链接
            if (c == "h" || c == "H"), let bare = matchBareHTTPURL(chars, at: i),
               let url = URL(string: bare.url),
               let scheme = url.scheme?.lowercased(),
               allowedLinkSchemes.contains(scheme) {
                flushPlain()
                let shownURL: String = {
                    if compactLocalPaths, bare.url.count > 36, let host = url.host, !host.isEmpty {
                        let cleanHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
                        return "\(cleanHost) ↗"
                    }
                    return bare.url
                }()
                var seg = AttributedString(shownURL)
                seg.font = resolvedFont(size: fontSize, bold: bold, italic: italic)
                seg.link = url
                seg.foregroundColor = palette.link
                seg.underlineStyle = .single
                out.append(seg)
                i = bare.nextIndex
                continue
            }

            // **加粗** / __加粗__
            if (c == "*" || c == "_"), i + 1 < chars.count, chars[i + 1] == c {
                if let close = findClosingRun(chars, from: i + 2, char: c, count: 2) {
                    let inner = String(chars[(i + 2)..<close])
                    if !inner.isEmpty {
                        flushPlain()
                        out.append(buildAttributed(
                            inner,
                            fontSize: fontSize,
                            bold: true,
                            italic: italic,
                            strike: strike,
                            compactLocalPaths: compactLocalPaths,
                            palette: palette
                        ))
                        i = close + 2
                        continue
                    }
                }
            }

            // ~~删除线~~
            if c == "~", i + 1 < chars.count, chars[i + 1] == "~" {
                if let close = findClosingRun(chars, from: i + 2, char: "~", count: 2) {
                    let inner = String(chars[(i + 2)..<close])
                    if !inner.isEmpty {
                        flushPlain()
                        out.append(buildAttributed(
                            inner,
                            fontSize: fontSize,
                            bold: bold,
                            italic: italic,
                            strike: true,
                            compactLocalPaths: compactLocalPaths,
                            palette: palette
                        ))
                        i = close + 2
                        continue
                    }
                }
            }

            // *斜体* / _斜体_
            if c == "*" || (c == "_" && isItalicBoundary(chars, at: i, isOpen: true)) {
                if let close = findSingleDelimiterClose(chars, from: i + 1, char: c) {
                    let inner = String(chars[(i + 1)..<close])
                    if !inner.isEmpty, !(c == "_" && !isItalicBoundary(chars, at: close, isOpen: false)) {
                        flushPlain()
                        out.append(buildAttributed(
                            inner,
                            fontSize: fontSize,
                            bold: bold,
                            italic: true,
                            strike: strike,
                            compactLocalPaths: compactLocalPaths,
                            palette: palette
                        ))
                        i = close + 1
                        continue
                    }
                }
            }

            plainBuffer.append(c)
            i += 1
        }

        flushPlain()
        return out
    }

    private static func resolvedFont(size: CGFloat, bold: Bool, italic: Bool) -> Font {
        var font = Font.system(size: size, weight: bold ? .semibold : .regular)
        if italic { font = font.italic() }
        return font
    }
}

// MARK: - 纸面级原生 Markdown 视图

struct PaperMarkdownView: View {
    enum Style {
        case body    // 13.5pt，适合任务正文 / 结果 / 知识卡主内容
        case compact // 12.5pt，适合横幅 / 抽屉 / 清单项摘要 / 紧凑面板

        var fontSize: CGFloat {
            switch self {
            case .body: return 13.5
            case .compact: return 12.5
            }
        }

        var lineSpacing: CGFloat {
            switch self {
            case .body: return 4
            case .compact: return 3
            }
        }

        var blockSpacing: CGFloat {
            switch self {
            case .body: return 9
            case .compact: return 7
            }
        }
    }

    let text: String
    var style: Style = .body
    var onDarkBanner: Bool = false
    var foregroundOverride: Color? = nil

    var body: some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let blocks = PaperMarkdownParser.parse(trimmed)
            let palette = PaperMarkdownPalette.make(onDarkBanner: onDarkBanner, foregroundOverride: foregroundOverride)
            VStack(alignment: .leading, spacing: style.blockSpacing) {
                ForEach(Array(blocks.enumerated()), id: \.offset) { _, block in
                    PaperMarkdownBlockView(block: block, style: style, palette: palette)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .textSelection(.enabled)
            .environment(\.openURL, OpenURLAction { url in
                if url.isFileURL {
                    NSWorkspace.shared.open(url)
                    return .handled
                }
                return .systemAction
            })
        }
    }
}

private struct PaperMarkdownBlockView: View {
    let block: PaperMarkdownBlock
    let style: PaperMarkdownView.Style
    let palette: PaperMarkdownPalette

    var body: some View {
        switch block {
        case .heading(let level, let text):
            let headingSize: CGFloat = {
                switch level {
                case 1: return style.fontSize + 3.5
                case 2: return style.fontSize + 2.0
                case 3: return style.fontSize + 1.0
                default: return style.fontSize
                }
            }()
            Text(PaperMarkdownInline.render(text, fontSize: headingSize, baseWeight: .semibold, palette: palette))
                .lineSpacing(style.lineSpacing)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, level <= 2 ? 3 : 1)

        case .paragraph(let text):
            Text(PaperMarkdownInline.render(text, fontSize: style.fontSize, palette: palette))
                .lineSpacing(style.lineSpacing)
                .fixedSize(horizontal: false, vertical: true)

        case .bulletList(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    HStack(alignment: .firstTextBaseline, spacing: 7) {
                        if let checked = item.checked {
                            Image(systemName: checked ? "checkmark.square.fill" : "square")
                                .font(.system(size: style.fontSize - 1.5, weight: .medium))
                                .foregroundStyle(checked ? Theme.Status.positive : palette.tertiary)
                                .frame(width: 14, alignment: .center)
                        } else {
                            Text(item.indent > 0 ? "◦" : "•")
                                .font(.system(size: style.fontSize, weight: .semibold))
                                .foregroundStyle(palette.tertiary)
                                .frame(width: 12, alignment: .center)
                        }
                        Text(PaperMarkdownInline.render(item.text, fontSize: style.fontSize, palette: palette))
                            .lineSpacing(style.lineSpacing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.indent) * 14)
                }
            }

        case .orderedList(let items):
            VStack(alignment: .leading, spacing: 4) {
                ForEach(Array(items.enumerated()), id: \.offset) { idx, item in
                    HStack(alignment: .firstTextBaseline, spacing: 6) {
                        Text("\(item.ordinal ?? (idx + 1)).")
                            .font(.system(size: style.fontSize - 1, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.tertiary)
                            .frame(minWidth: 18, alignment: .trailing)
                        Text(PaperMarkdownInline.render(item.text, fontSize: style.fontSize, palette: palette))
                            .lineSpacing(style.lineSpacing)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(.leading, CGFloat(item.indent) * 14)
                }
            }

        case .blockquote(let innerBlocks):
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(palette.quoteRail)
                    .frame(width: 2.5)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: max(4, style.blockSpacing - 2)) {
                    ForEach(Array(innerBlocks.enumerated()), id: \.offset) { _, inner in
                        PaperMarkdownBlockView(
                            block: inner,
                            style: style,
                            palette: PaperMarkdownPalette(
                                text: palette.secondary,
                                strong: palette.text,
                                secondary: palette.secondary,
                                tertiary: palette.tertiary,
                                codeText: palette.codeText,
                                codeBg: palette.codeBg,
                                codeBlockBg: palette.codeBlockBg,
                                border: palette.border,
                                tableHeaderBg: palette.tableHeaderBg,
                                quoteRail: palette.quoteRail,
                                link: palette.link
                            )
                        )
                    }
                }
            }
            .padding(.vertical, 2)

        case .codeBlock(let language, let code):
            PaperMarkdownCodeBlockView(language: language, code: code, palette: palette)

        case .table(let headers, let alignments, let rows):
            PaperMarkdownTableView(
                headers: headers,
                alignments: alignments,
                rows: rows,
                fontSize: max(11.5, style.fontSize - 1),
                palette: palette
            )

        case .thematicBreak:
            Rectangle()
                .fill(palette.border)
                .frame(height: 1)
                .padding(.vertical, 3)
                .accessibilityHidden(true)
        }
    }
}

private struct PaperMarkdownCodeBlockView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let language: String?
    let code: String
    let palette: PaperMarkdownPalette
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Text((language?.isEmpty == false) ? language! : "代码")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.tertiary)
                Spacer(minLength: 8)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(code, forType: .string)
                    Theme.Motion.run(Theme.Motion.echo, reduceMotion: reduceMotion) { copied = true }
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 1_500_000_000)
                        Theme.Motion.run(Theme.Motion.echo, reduceMotion: reduceMotion) { copied = false }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: copied ? "checkmark" : "doc.on.doc")
                            .font(.system(size: 9.5))
                        Text(copied ? "已复制" : "复制")
                            .font(.system(size: 10.5, weight: .medium))
                    }
                    .foregroundStyle(copied ? Theme.Status.positive : palette.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                }
                .buttonStyle(PaperPressButtonStyle(hoverWash: true, cornerRadius: 4))
                .help("复制代码块")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(palette.tableHeaderBg)

            Rectangle()
                .fill(palette.border)
                .frame(height: 1)

            ScrollView(.horizontal, showsIndicators: true) {
                Text(code)
                    .font(.system(size: 11.5, design: .monospaced))
                    .lineSpacing(3)
                    .foregroundStyle(palette.codeText)
                    .textSelection(.enabled)
                    .fixedSize(horizontal: true, vertical: true)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
        }
        .background(palette.codeBlockBg, in: RoundedRectangle(cornerRadius: Theme.Radius.sm))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(palette.border, lineWidth: 1))
    }
}

private struct PaperMarkdownTableView: View {
    let headers: [String]
    let alignments: [PaperMarkdownAlign]
    let rows: [[String]]
    let fontSize: CGFloat
    let palette: PaperMarkdownPalette

    private var columnWidths: [CGFloat] {
        Self.computeColumnWidths(headers: headers, rows: rows)
    }

    static func computeColumnWidths(headers: [String], rows: [[String]]) -> [CGFloat] {
        headers.indices.map { col in
            var maxWeight = visualLineWeight(headers[col])
            for row in rows where col < row.count {
                maxWeight = max(maxWeight, visualLineWeight(row[col]))
            }
            if maxWeight <= 4.5 {
                return 44
            } else if maxWeight <= 13 {
                return min(140, max(82, round(maxWeight * 8.2 + 22)))
            } else if maxWeight <= 28 {
                return min(228, max(140, round(maxWeight * 7.4 + 24)))
            } else {
                return min(288, max(220, round(maxWeight * 6.0 + 24)))
            }
        }
    }

    private static func visualLineWeight(_ rawCell: String) -> CGFloat {
        let withBreaks = rawCell.replacingOccurrences(
            of: #"<br\s*/?>"#,
            with: "\n",
            options: [.regularExpression, .caseInsensitive]
        )
        var best: CGFloat = 0
        for line in withBreaks.components(separatedBy: "\n") {
            var plain = MarkdownPlainText.stripInline(line).trimmingCharacters(in: .whitespaces)
            if existingLocalFileURL(for: plain) != nil {
                plain = displayLocalPathLabel(plain, compact: true)
            } else if plain.lowercased().hasPrefix("https://") || plain.lowercased().hasPrefix("http://"),
                      plain.count > 36,
                      let host = URL(string: plain)?.host {
                plain = "\(host) ↗"
            }
            var w: CGFloat = 0
            for scalar in plain.unicodeScalars {
                w += scalar.value > 0x2E7F ? 1.75 : 1.0
            }
            best = max(best, w)
        }
        return best
    }

    var body: some View {
        let widths = columnWidths
        ScrollView(.horizontal, showsIndicators: true) {
            Grid(alignment: .topLeading, horizontalSpacing: 0, verticalSpacing: 0) {
                GridRow {
                    ForEach(Array(headers.enumerated()), id: \.offset) { col, text in
                        let align = col < alignments.count ? alignments[col] : .leading
                        let colWidth = col < widths.count ? widths[col] : 160
                        Text(PaperMarkdownInline.render(text, fontSize: fontSize, baseWeight: .semibold, compactLocalPaths: true, palette: palette))
                            .multilineTextAlignment(align.textAlignment)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(width: colWidth, alignment: Alignment(horizontal: align.horizontalAlignment, vertical: .top))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .frame(maxHeight: .infinity, alignment: .top)
                            .background(palette.tableHeaderBg)
                            .overlay(alignment: .trailing) {
                                if col < headers.count - 1 {
                                    Rectangle().fill(palette.border).frame(width: 1)
                                }
                            }
                    }
                }
                .overlay(alignment: .bottom) {
                    Rectangle().fill(palette.border).frame(height: 1)
                }

                ForEach(Array(rows.enumerated()), id: \.offset) { rowIdx, row in
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { col, cell in
                            let align = col < alignments.count ? alignments[col] : .leading
                            let colWidth = col < widths.count ? widths[col] : 160
                            Text(PaperMarkdownInline.render(cell, fontSize: fontSize, compactLocalPaths: true, palette: palette))
                                .multilineTextAlignment(align.textAlignment)
                                .fixedSize(horizontal: false, vertical: true)
                                .frame(width: colWidth, alignment: Alignment(horizontal: align.horizontalAlignment, vertical: .top))
                                .padding(.horizontal, 9)
                                .padding(.vertical, 7)
                                .frame(maxHeight: .infinity, alignment: .top)
                                .background(rowIdx.isMultiple(of: 2) ? Color.clear : palette.tableHeaderBg.opacity(0.45))
                                .overlay(alignment: .trailing) {
                                    if col < row.count - 1 {
                                        Rectangle().fill(palette.border).frame(width: 1)
                                    }
                                }
                        }
                    }
                    .overlay(alignment: .bottom) {
                        if rowIdx < rows.count - 1 {
                            Rectangle().fill(palette.border).frame(height: 1)
                        }
                    }
                }
            }
            .background(Color.white.opacity(0.001))
        }
        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.sm))
        .overlay(RoundedRectangle(cornerRadius: Theme.Radius.sm).stroke(palette.border, lineWidth: 1))
    }
}

// MARK: - 可折叠纸面 Markdown 视图（超过阈值默认紧凑预览，展开显示完整富文本）

struct CollapsibleMarkdownView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let text: String
    var style: PaperMarkdownView.Style = .body
    var previewLineLimit: Int = 4
    var expandCharThreshold: Int = 180
    var expandLineThreshold: Int = 4
    var onDarkBanner: Bool = false
    var foregroundOverride: Color? = nil
    var accessibilityContext: String = ""

    @State private var expanded = false

    private var needsCollapse: Bool {
        text.count > expandCharThreshold || text.filter { $0 == "\n" }.count >= expandLineThreshold
    }

    var body: some View {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let palette = PaperMarkdownPalette.make(onDarkBanner: onDarkBanner, foregroundOverride: foregroundOverride)
            VStack(alignment: .leading, spacing: Theme.Space.xs) {
                if needsCollapse && !expanded {
                    Text(MarkdownPlainText.stripMultiline(trimmed, keepListBullets: true))
                        .font(.system(size: style.fontSize))
                        .lineSpacing(style.lineSpacing)
                        .foregroundStyle(palette.text)
                        .lineLimit(previewLineLimit)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    PaperMarkdownView(
                        text: trimmed,
                        style: style,
                        onDarkBanner: onDarkBanner,
                        foregroundOverride: foregroundOverride
                    )
                }

                if needsCollapse {
                    Button(expanded ? "收起 ▴" : "展开全部 ▾") {
                        Theme.Motion.run(Theme.Motion.panel, reduceMotion: reduceMotion) {
                            expanded.toggle()
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.caption)
                    .foregroundStyle(palette.tertiary)
                    .accessibilityLabel(expanded ? "收起\(accessibilityContext)" : "展开\(accessibilityContext)全文")
                }
            }
        }
    }
}
