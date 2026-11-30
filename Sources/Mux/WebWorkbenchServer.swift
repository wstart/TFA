import Darwin
import Foundation

// MARK: - HTTP 请求 / 响应值类型

struct WebHTTPRequest: Sendable {
    var method: String
    /// 不含 query，如 `"/api/snapshot"`。
    var path: String
    var query: [String: String]
    /// Header key 统一小写，如 `"cookie"`、`"x-tfa-csrf"`、`"x-forwarded-for"`。
    var headers: [String: String]
    var cookies: [String: String]
    var body: Data
    var remoteAddress: String
}

struct WebHTTPResponse: Sendable {
    var status: Int
    /// 有序列表以支持多条 `Set-Cookie`。
    var headers: [(String, String)]
    var body: Data

    static func json(_ object: Any, status: Int = 200, extraHeaders: [(String, String)] = []) -> WebHTTPResponse {
        let data = (try? JSONSerialization.data(withJSONObject: object, options: [.fragmentsAllowed])) ?? Data("{}".utf8)
        let baseHeaders: [(String, String)] = [
            ("Content-Type", "application/json; charset=utf-8"),
            ("Cache-Control", "no-store"),
        ]
        return WebHTTPResponse(status: status, headers: baseHeaders + extraHeaders, body: data)
    }

    static func jsonEncodable<T: Encodable>(
        _ value: T,
        status: Int = 200,
        extraHeaders: [(String, String)] = []
    ) -> WebHTTPResponse {
        let encoder = JSONEncoder()
        let data = (try? encoder.encode(value)) ?? Data("{}".utf8)
        let baseHeaders: [(String, String)] = [
            ("Content-Type", "application/json; charset=utf-8"),
            ("Cache-Control", "no-store"),
        ]
        return WebHTTPResponse(status: status, headers: baseHeaders + extraHeaders, body: data)
    }

    static func error(_ code: String, _ message: String, status: Int = 400) -> WebHTTPResponse {
        json(["ok": false, "error": code, "message": message], status: status)
    }

    static func staticFile(
        data: Data,
        contentType: String,
        extraHeaders: [(String, String)] = []
    ) -> WebHTTPResponse {
        let baseHeaders: [(String, String)] = [
            ("Content-Type", contentType),
            ("Cache-Control", "no-cache"),
        ]
        return WebHTTPResponse(status: 200, headers: baseHeaders + extraHeaders, body: data)
    }
}

// MARK: - 仅回环轻量 HTTP/1.1 服务（严格绑定 127.0.0.1）

/// 严格绑定 `127.0.0.1`（`INADDR_LOOPBACK`）的轻量 HTTP/1.1 服务，绝不监听 `0.0.0.0`。
final class WebWorkbenchServer: @unchecked Sendable {
    typealias Handler = @Sendable (WebHTTPRequest) async -> WebHTTPResponse

    enum ServerError: LocalizedError {
        case socketFailed(Int32)
        case bindFailed(Int32)
        case listenFailed(Int32)
        case getsocknameFailed(Int32)

        var errorDescription: String? {
            switch self {
            case .socketFailed(let e): return "无法创建回环套接字（errno=\(e)）"
            case .bindFailed(let e): return "无法绑定 127.0.0.1（errno=\(e)）"
            case .listenFailed(let e): return "无法监听本地端口（errno=\(e)）"
            case .getsocknameFailed(let e): return "无法读取已分配端口（errno=\(e)）"
            }
        }
    }

    private static let maxHeaderBytes = 64 * 1024
    private static let maxBodyBytes = 10 * 1024 * 1024
    private static let headerDelimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n

    private let staticRoot: URL?
    private let handler: Handler
    private let stateLock = NSLock()
    private let acceptQueue = DispatchQueue(label: "com.tfa.webworkbench.accept", qos: .userInitiated)
    private let ioQueue = DispatchQueue(label: "com.tfa.webworkbench.io", qos: .userInitiated, attributes: .concurrent)

    private var listenFD: Int32 = -1
    private var _port: Int = 0
    private var _isRunning: Bool = false

    init(staticRoot: URL? = WebWorkbenchServer.defaultStaticRoot(), handler: @escaping Handler) {
        self.staticRoot = staticRoot?.standardizedFileURL
        self.handler = handler
    }

    deinit {
        stop()
    }

    static func defaultStaticRoot() -> URL? {
        let fm = FileManager.default
        if let bundleRes = Bundle.main.resourceURL?.appendingPathComponent("web-workbench", isDirectory: true),
           fm.fileExists(atPath: bundleRes.path) {
            return bundleRes.standardizedFileURL
        }
        // 开发 / swift test 回退：从 Sources/Mux/WebWorkbenchServer.swift 上溯至仓库根目录 Resources/web-workbench
        let sourceRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Sources/Mux
            .deletingLastPathComponent() // Sources
            .deletingLastPathComponent() // <repo root>
            .appendingPathComponent("Resources/web-workbench", isDirectory: true)
        if fm.fileExists(atPath: sourceRoot.path) {
            return sourceRoot.standardizedFileURL
        }
        let cwdFallback = URL(fileURLWithPath: fm.currentDirectoryPath)
            .appendingPathComponent("Resources/web-workbench", isDirectory: true)
        if fm.fileExists(atPath: cwdFallback.path) {
            return cwdFallback.standardizedFileURL
        }
        return nil
    }

    var port: Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _port
    }

    var isRunning: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isRunning
    }

    /// 同步在 `127.0.0.1` 完成 `bind` + `listen` + `getsockname` 并立即返回实际端口。
    @discardableResult
    func start(preferredPort: Int = 0) throws -> Int {
        stateLock.lock()
        if _isRunning, _port > 0 {
            let existing = _port
            stateLock.unlock()
            return existing
        }
        stateLock.unlock()

        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw ServerError.socketFailed(errno)
        }

        var yes: Int32 = 1
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        _ = Darwin.setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))

        let clampedPreferred = UInt16(max(0, min(65535, preferredPort)))
        do {
            try bindLoopback(fd: fd, port: clampedPreferred)
        } catch ServerError.bindFailed(let code) where code == EADDRINUSE && clampedPreferred != 0 {
            // 首选端口被占用时优雅回退至系统分配的空闲回环端口
            do {
                try bindLoopback(fd: fd, port: 0)
            } catch {
                Darwin.close(fd)
                throw error
            }
        } catch {
            Darwin.close(fd)
            throw error
        }

        if Darwin.listen(fd, 128) != 0 {
            let err = errno
            Darwin.close(fd)
            throw ServerError.listenFailed(err)
        }

        var boundAddr = sockaddr_in()
        var addrLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameStatus = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &addrLen)
            }
        }
        guard nameStatus == 0 else {
            let err = errno
            Darwin.close(fd)
            throw ServerError.getsocknameFailed(err)
        }

        let actualPort = Int(UInt16(bigEndian: boundAddr.sin_port))

        stateLock.lock()
        // 若并发调用了 start，释放本次冗余 fd
        if _isRunning, _port > 0 {
            let existing = _port
            stateLock.unlock()
            Darwin.close(fd)
            return existing
        }
        self.listenFD = fd
        self._port = actualPort
        self._isRunning = true
        stateLock.unlock()

        acceptQueue.async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        return actualPort
    }

    func stop() {
        stateLock.lock()
        let fd = listenFD
        listenFD = -1
        _port = 0
        _isRunning = false
        stateLock.unlock()

        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    // MARK: - Socket 绑定与接收循环

    private func bindLoopback(fd: Int32, port: UInt16) throws {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: in_addr_t(INADDR_LOOPBACK).bigEndian) // 严格 127.0.0.1

        let status = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if status != 0 {
            throw ServerError.bindFailed(errno)
        }
    }

    private func acceptLoop(listenFD: Int32) {
        while isRunning {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                    Darwin.accept(listenFD, sockPtr, &clientLen)
                }
            }
            if clientFD < 0 {
                let err = errno
                if err == EINTR { continue }
                if !isRunning || err == EBADF || err == EINVAL { break }
                continue
            }

            let remote = formatIPv4(clientAddr.sin_addr)
            ioQueue.async { [weak self] in
                guard let self else {
                    Darwin.close(clientFD)
                    return
                }
                self.handleConnection(clientFD: clientFD, remoteAddress: remote)
            }
        }
    }

    private func handleConnection(clientFD: Int32, remoteAddress: String) {
        var yes: Int32 = 1
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
        var timeout = timeval(tv_sec: 15, tv_usec: 0)
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
        _ = Darwin.setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))

        let parsed = readHTTPRequest(fd: clientFD, remoteAddress: remoteAddress)
        switch parsed {
        case .empty:
            Darwin.close(clientFD)
        case .badRequest(let status, let code, let message):
            let resp = WebHTTPResponse.error(code, message, status: status)
            Self.writeHTTPResponse(fd: clientFD, response: resp)
            _ = Darwin.shutdown(clientFD, SHUT_WR)
            Darwin.close(clientFD)
        case .request(let req):
            Task { [handler, staticRoot] in
                let response = await Self.dispatch(request: req, staticRoot: staticRoot, handler: handler)
                Self.writeHTTPResponse(fd: clientFD, response: response)
                _ = Darwin.shutdown(clientFD, SHUT_WR)
                Darwin.close(clientFD)
            }
        }
    }

    // MARK: - 静态资源与路由分发

    private static func dispatch(
        request: WebHTTPRequest,
        staticRoot: URL?,
        handler: Handler
    ) async -> WebHTTPResponse {
        // 非 /api/ 的 GET 请求：带 ?k= 交 handler 种门禁 Cookie 并 302 隐藏敏感参数；否则直接提供静态资源
        if request.method == "GET", !request.path.hasPrefix("/api/") {
            if let k = request.query["k"], !k.isEmpty {
                return await handler(request)
            }
            if let root = staticRoot {
                return serveStatic(path: request.path, root: root)
            }
            return await handler(request)
        }
        return await handler(request)
    }

    private static func serveStatic(path: String, root: URL) -> WebHTTPResponse {
        guard !path.contains("\0") else {
            return WebHTTPResponse.error("bad_request", "非法路径", status: 400)
        }
        let cleanRel = path == "/" || path.isEmpty ? "index.html" : String(path.drop(while: { $0 == "/" }))
        let components = cleanRel.split(separator: "/")
        if components.contains("..") {
            return WebHTTPResponse.error("forbidden", "禁止访问该路径", status: 403)
        }

        let rootPath = root.standardizedFileURL.path
        let candidate = root.appendingPathComponent(cleanRel).standardizedFileURL
        guard candidate.path == rootPath || candidate.path.hasPrefix(rootPath + "/") else {
            return WebHTTPResponse.error("forbidden", "禁止访问该路径", status: 403)
        }

        let fm = FileManager.default
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: candidate.path, isDirectory: &isDir), !isDir.boolValue,
           let data = try? Data(contentsOf: candidate) {
            return WebHTTPResponse.staticFile(data: data, contentType: mimeType(for: candidate.pathExtension))
        }

        // SPA 前端路由（无文件扩展名）回退到 index.html
        if candidate.pathExtension.isEmpty {
            let indexURL = root.appendingPathComponent("index.html").standardizedFileURL
            if fm.fileExists(atPath: indexURL.path), let data = try? Data(contentsOf: indexURL) {
                return WebHTTPResponse.staticFile(data: data, contentType: "text/html; charset=utf-8")
            }
        }

        return WebHTTPResponse.error("not_found", "找不到请求的资源", status: 404)
    }

    private static func mimeType(for ext: String) -> String {
        switch ext.lowercased() {
        case "html", "htm": return "text/html; charset=utf-8"
        case "js", "mjs": return "application/javascript; charset=utf-8"
        case "css": return "text/css; charset=utf-8"
        case "json", "map": return "application/json; charset=utf-8"
        case "svg": return "image/svg+xml"
        case "png": return "image/png"
        case "jpg", "jpeg": return "image/jpeg"
        case "ico": return "image/x-icon"
        case "woff2": return "font/woff2"
        case "woff": return "font/woff"
        case "txt": return "text/plain; charset=utf-8"
        default: return "application/octet-stream"
        }
    }

    // MARK: - HTTP/1.1 完整读取（支持大包 Content-Length 循环读取）

    private enum ReadResult {
        case empty
        case badRequest(status: Int, code: String, message: String)
        case request(WebHTTPRequest)
    }

    private func readHTTPRequest(fd: Int32, remoteAddress: String) -> ReadResult {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 16 * 1024)
        var headerEndRange: Range<Data.Index>?

        while headerEndRange == nil {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n < 0 {
                if errno == EINTR { continue }
                return buffer.isEmpty ? .empty : .badRequest(status: 408, code: "timeout", message: "读取请求超时")
            }
            if n == 0 {
                return buffer.isEmpty ? .empty : .badRequest(status: 400, code: "bad_request", message: "请求不完整")
            }
            buffer.append(contentsOf: chunk[0..<n])
            if let range = buffer.range(of: Self.headerDelimiter) {
                headerEndRange = range
                break
            }
            if buffer.count > Self.maxHeaderBytes {
                return .badRequest(status: 431, code: "headers_too_large", message: "请求头过大")
            }
        }

        guard let delimiterRange = headerEndRange else {
            return .badRequest(status: 400, code: "bad_request", message: "请求头格式无效")
        }

        let headerData = buffer[buffer.startIndex..<delimiterRange.lowerBound]
        guard let headerString = String(data: headerData, encoding: .utf8)
            ?? String(data: headerData, encoding: .isoLatin1) else {
            return .badRequest(status: 400, code: "bad_request", message: "请求头编码无效")
        }

        let lines = headerString.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.isEmpty else {
            return .badRequest(status: 400, code: "bad_request", message: "缺少请求行")
        }
        let reqParts = requestLine.split(separator: " ", omittingEmptySubsequences: true)
        guard reqParts.count >= 2 else {
            return .badRequest(status: 400, code: "bad_request", message: "请求行格式错误")
        }

        let method = String(reqParts[0]).uppercased()
        let rawTarget = String(reqParts[1])
        let (path, query) = parseTarget(rawTarget)

        var headers: [String: String] = [:]
        for line in lines.dropFirst() where !line.isEmpty {
            guard let colon = line.firstIndex(of: ":") else { continue }
            let key = line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let val = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            if key == "cookie", let existing = headers[key] {
                headers[key] = "\(existing); \(val)"
            } else {
                headers[key] = val
            }
        }

        let contentLength: Int
        if let rawLen = headers["content-length"] {
            guard let parsedLen = Int(rawLen), parsedLen >= 0 else {
                return .badRequest(status: 400, code: "bad_request", message: "无效的 Content-Length")
            }
            guard parsedLen <= Self.maxBodyBytes else {
                return .badRequest(status: 413, code: "payload_too_large", message: "请求体超过大小限制")
            }
            contentLength = parsedLen
        } else {
            contentLength = 0
        }

        var body = Data(buffer[delimiterRange.upperBound...])
        if contentLength > 0, body.count < contentLength {
            if headers["expect"]?.lowercased() == "100-continue" {
                Self.writeAll(fd: fd, data: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8))
            }
            body.reserveCapacity(contentLength)
            while body.count < contentLength {
                let remaining = contentLength - body.count
                let toRead = min(chunk.count, remaining)
                let n = Darwin.recv(fd, &chunk, toRead, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    return .badRequest(status: 408, code: "timeout", message: "读取请求体超时")
                }
                if n == 0 {
                    return .badRequest(status: 400, code: "bad_request", message: "请求体未传完")
                }
                body.append(contentsOf: chunk[0..<n])
            }
        }
        if body.count > contentLength {
            body = Data(body.prefix(contentLength))
        }

        let cookies = parseCookies(headers["cookie"])
        return .request(WebHTTPRequest(
            method: method,
            path: path,
            query: query,
            headers: headers,
            cookies: cookies,
            body: body,
            remoteAddress: remoteAddress
        ))
    }

    // MARK: - HTTP/1.1 写出

    private static func writeHTTPResponse(fd: Int32, response: WebHTTPResponse) {
        var headerText = "HTTP/1.1 \(response.status) \(reasonPhrase(for: response.status))\r\n"
        var hasContentLength = false
        var hasConnection = false
        var hasNoSniff = false
        var hasReferrer = false
        var hasFrame = false

        for (rawKey, rawVal) in response.headers {
            let k = rawKey.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            let v = rawVal.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            let lower = k.lowercased()
            if lower == "content-length" { hasContentLength = true }
            if lower == "connection" { hasConnection = true }
            if lower == "x-content-type-options" { hasNoSniff = true }
            if lower == "referrer-policy" { hasReferrer = true }
            if lower == "x-frame-options" { hasFrame = true }
            headerText += "\(k): \(v)\r\n"
        }

        if !hasNoSniff { headerText += "X-Content-Type-Options: nosniff\r\n" }
        if !hasReferrer { headerText += "Referrer-Policy: no-referrer\r\n" }
        if !hasFrame { headerText += "X-Frame-Options: DENY\r\n" }
        if !hasContentLength { headerText += "Content-Length: \(response.body.count)\r\n" }
        if !hasConnection { headerText += "Connection: close\r\n" }
        headerText += "\r\n"

        var wire = Data(headerText.utf8)
        wire.append(response.body)
        writeAll(fd: fd, data: wire)
    }

    private static func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var sent = 0
            while sent < rawBuf.count {
                let n = Darwin.send(fd, base.advanced(by: sent), rawBuf.count - sent, 0)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                sent += n
            }
        }
    }

    // MARK: - URL / Cookie / IP 解析辅助

    private func parseTarget(_ rawTarget: String) -> (String, [String: String]) {
        let rawPath: String
        let rawQuery: String?
        if let qIdx = rawTarget.firstIndex(of: "?") {
            rawPath = String(rawTarget[..<qIdx])
            rawQuery = String(rawTarget[rawTarget.index(after: qIdx)...])
        } else {
            rawPath = rawTarget
            rawQuery = nil
        }
        let decodedPath = rawPath.removingPercentEncoding ?? rawPath
        let normalizedPath = decodedPath.isEmpty ? "/" : decodedPath

        var query: [String: String] = [:]
        if let rawQuery, !rawQuery.isEmpty {
            for pair in rawQuery.split(separator: "&", omittingEmptySubsequences: true) {
                if let eq = pair.firstIndex(of: "=") {
                    let k = decodeFormComponent(String(pair[..<eq]))
                    let v = decodeFormComponent(String(pair[pair.index(after: eq)...]))
                    if !k.isEmpty { query[k] = v }
                } else {
                    let k = decodeFormComponent(String(pair))
                    if !k.isEmpty { query[k] = "" }
                }
            }
        }
        return (normalizedPath, query)
    }

    private func decodeFormComponent(_ s: String) -> String {
        s.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? s
    }

    private func parseCookies(_ header: String?) -> [String: String] {
        guard let header, !header.isEmpty else { return [:] }
        var out: [String: String] = [:]
        for part in header.split(separator: ";") {
            guard let eq = part.firstIndex(of: "=") else { continue }
            let key = part[..<eq].trimmingCharacters(in: .whitespaces)
            let val = part[part.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if !key.isEmpty {
                out[key] = val
            }
        }
        return out
    }

    private func formatIPv4(_ addr: in_addr) -> String {
        var copy = addr
        var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
        guard Darwin.inet_ntop(AF_INET, &copy, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
            return "127.0.0.1"
        }
        return String(cString: buf)
    }

    private static func reasonPhrase(for status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 201: return "Created"
        case 204: return "No Content"
        case 302: return "Found"
        case 304: return "Not Modified"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 408: return "Request Timeout"
        case 409: return "Conflict"
        case 413: return "Payload Too Large"
        case 422: return "Unprocessable Entity"
        case 429: return "Too Many Requests"
        case 431: return "Request Header Fields Too Large"
        case 500: return "Internal Server Error"
        case 503: return "Service Unavailable"
        default: return "Status"
        }
    }
}
