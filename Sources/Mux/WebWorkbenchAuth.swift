import CryptoKit
import Foundation
import Security

// MARK: - 密钥持久化模型

/// 内置远程 Web 工作台的安全凭据（持久化于 AppModel.hostPasswords["webworkbench.secrets.v1"]）。
struct WebWorkbenchSecrets: Codable, Equatable, Sendable {
    /// 24 字符 URL-safe 随机门禁串（第一因子，随 `?k=` 分发）。
    var entryToken: String
    /// RFC 4648 Base32 编码的 20 字节 TOTP 密钥（第二因子，兼容 iOS 密码 / Google Authenticator）。
    var totpSecret: String
    /// 32 字节（64 位十六进制）HMAC-SHA256 会话签名密钥。
    var signingKeyHex: String
    /// 会话代次：递增即可立即吊销全部已登录设备。
    var sessionEpoch: Int

    static func generate() -> WebWorkbenchSecrets {
        let entryBytes = randomBytes(count: 18) // 18 bytes -> 24 URL-safe base64 chars
        let entryToken = base64URLEncode(entryBytes)
        let totpBytes = randomBytes(count: 20)  // 160-bit RFC 6238 secret
        let totpSecret = TOTPGenerator.base32Encode(totpBytes)
        let signingKeyHex = hexEncode(randomBytes(count: 32))
        return WebWorkbenchSecrets(
            entryToken: entryToken,
            totpSecret: totpSecret,
            signingKeyHex: signingKeyHex,
            sessionEpoch: 1
        )
    }
}

// MARK: - RFC 6238 TOTP & RFC 4648 Base32

enum TOTPGenerator {
    private static let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")

    static func base32Encode(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        var out = ""
        out.reserveCapacity((data.count * 8 + 4) / 5)
        var buffer: UInt32 = 0
        var bitsLeft = 0
        for byte in data {
            buffer = (buffer << 8) | UInt32(byte)
            bitsLeft += 8
            while bitsLeft >= 5 {
                let index = Int((buffer >> UInt32(bitsLeft - 5)) & 0x1F)
                out.append(alphabet[index])
                bitsLeft -= 5
            }
        }
        if bitsLeft > 0 {
            let index = Int((buffer << UInt32(5 - bitsLeft)) & 0x1F)
            out.append(alphabet[index])
        }
        return out
    }

    static func base32Decode(_ string: String) -> Data? {
        let cleaned = string
            .uppercased()
            .filter { $0 != " " && $0 != "-" && $0 != "\t" && $0 != "\n" && $0 != "\r" && $0 != "=" }
        guard !cleaned.isEmpty else { return nil }

        var out = Data()
        out.reserveCapacity(cleaned.count * 5 / 8)
        var buffer: UInt32 = 0
        var bitsLeft = 0

        for scalar in cleaned.unicodeScalars {
            let val: UInt32
            switch scalar.value {
            case 65...90:  // A-Z
                val = scalar.value - 65
            case 50...55:  // 2-7
                val = scalar.value - 50 + 26
            default:
                return nil
            }
            buffer = (buffer << 5) | val
            bitsLeft += 5
            if bitsLeft >= 8 {
                let byte = UInt8((buffer >> UInt32(bitsLeft - 8)) & 0xFF)
                out.append(byte)
                bitsLeft -= 8
            }
        }
        return out.isEmpty ? nil : out
    }

    static func code(secretBase32: String, date: Date = Date(), digits: Int = 6, period: Int = 30) -> String? {
        guard digits >= 1, digits <= 9, period > 0, let keyData = base32Decode(secretBase32) else {
            return nil
        }
        let unixSeconds = Int64(floor(date.timeIntervalSince1970))
        let counter = UInt64(max(0, unixSeconds / Int64(period)))
        return hotp(keyData: keyData, counter: counter, digits: digits)
    }

    static func secondsRemaining(date: Date = Date(), period: Int = 30) -> Int {
        guard period > 0 else { return 0 }
        let sec = Int(floor(date.timeIntervalSince1970))
        let mod = ((sec % period) + period) % period
        return period - mod
    }

    static func verify(code: String, secretBase32: String, date: Date = Date(), window: Int = 1) -> Bool {
        let cleaned = code.filter { $0 != " " && $0 != "-" }
        guard cleaned.count == 6,
              cleaned.unicodeScalars.allSatisfy({ $0.value >= 48 && $0.value <= 57 }) else {
            return false
        }
        let span = max(0, window)
        var matched = false
        for step in (-span)...span {
            let candidateDate = date.addingTimeInterval(TimeInterval(step * 30))
            if let expected = Self.code(secretBase32: secretBase32, date: candidateDate, digits: 6, period: 30),
               constantTimeEquals(cleaned, expected) {
                matched = true
            }
        }
        return matched
    }

    static func otpauthURI(secretBase32: String, accountName: String, issuer: String = "TFA") -> String {
        let cleanSecret = secretBase32
            .uppercased()
            .filter { $0 != " " && $0 != "-" && $0 != "=" }
        let cleanIssuer = issuer.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanAccount = accountName.trimmingCharacters(in: .whitespacesAndNewlines)
        let labelRaw = cleanIssuer.isEmpty ? cleanAccount : "\(cleanIssuer):\(cleanAccount)"
        let encodedLabel = percentEncode(labelRaw)
        let encodedIssuer = percentEncode(cleanIssuer)
        return "otpauth://totp/\(encodedLabel)?secret=\(cleanSecret)&issuer=\(encodedIssuer)&algorithm=SHA1&digits=6&period=30"
    }

    private static func hotp(keyData: Data, counter: UInt64, digits: Int) -> String {
        var bigEndianCounter = counter.bigEndian
        let counterData = Data(bytes: &bigEndianCounter, count: MemoryLayout<UInt64>.size)
        let key = SymmetricKey(data: keyData)
        let mac = Data(HMAC<Insecure.SHA1>.authenticationCode(for: counterData, using: key))
        let offset = Int(mac[mac.count - 1] & 0x0F)
        let truncated: UInt32 =
            (UInt32(mac[offset] & 0x7F) << 24) |
            (UInt32(mac[offset + 1]) << 16) |
            (UInt32(mac[offset + 2]) << 8) |
            UInt32(mac[offset + 3])
        var modulo: UInt32 = 1
        for _ in 0..<digits { modulo *= 10 }
        let value = truncated % modulo
        return String(format: "%0\(digits)u", value)
    }

    private static func percentEncode(_ s: String) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return s.addingPercentEncoding(withAllowedCharacters: allowed) ?? s
    }
}

// MARK: - 会话鉴权器（含滑动窗口防爆破）

/// 线程安全鉴权器：门禁 Cookie + HMAC 签名会话 Cookie + CSRF 令牌 + 60 秒 5 次滑动窗口防爆破。
final class WebWorkbenchAuthenticator: @unchecked Sendable {
    static let gateCookieName = "tfa_wb_gate"
    static let sessionCookieName = "tfa_wb_session"

    private static let rateWindowSeconds: TimeInterval = 60
    private static let maxFailuresInWindow = 5
    private static let lockoutSeconds: TimeInterval = 60
    private static let trustedSessionSeconds = 7 * 24 * 3600
    private static let defaultSessionSeconds = 12 * 3600
    private static let gateCookieSeconds = 30 * 24 * 3600

    enum LoginError: Equatable, Error {
        case missingGate, invalidGate, invalidCode, rateLimited(retryAfter: Int)
    }

    private struct RateBucket {
        var failures: [Date] = []
        var lockedUntil: Date?
    }

    private let lock = NSLock()
    private var secrets: WebWorkbenchSecrets
    private var rateBuckets: [String: RateBucket] = [:]

    init(secrets: WebWorkbenchSecrets) {
        self.secrets = secrets
    }

    func updateSecrets(_ secrets: WebWorkbenchSecrets) {
        lock.lock()
        self.secrets = secrets
        lock.unlock()
    }

    var currentSecrets: WebWorkbenchSecrets {
        lock.lock()
        defer { lock.unlock() }
        return secrets
    }

    func hasValidGate(_ req: WebHTTPRequest) -> Bool {
        let s = currentSecrets
        if let cookieVal = req.cookies[Self.gateCookieName],
           !cookieVal.isEmpty,
           constantTimeEquals(cookieVal, gateDigest(for: s)) {
            return true
        }
        if let queryToken = req.query["k"],
           !queryToken.isEmpty,
           constantTimeEquals(queryToken, s.entryToken) {
            return true
        }
        return false
    }

    func isAuthenticated(_ req: WebHTTPRequest) -> Bool {
        let s = currentSecrets
        guard let rawCookie = req.cookies[Self.sessionCookieName] else { return false }
        return parseValidSession(rawCookie, secrets: s, now: Date()) != nil
    }

    func csrfToken(for req: WebHTTPRequest) -> String? {
        let s = currentSecrets
        guard let rawCookie = req.cookies[Self.sessionCookieName],
              let parsed = parseValidSession(rawCookie, secrets: s, now: Date()) else {
            return nil
        }
        return deriveCSRFToken(epoch: parsed.epoch, sessionID: parsed.sessionID, secrets: s)
    }

    /// 供登录成功响应从刚签发的 `Set-Cookie` 头中直接派生对应 CSRF 令牌。
    func csrfToken(fromSetCookieHeaders headers: [(String, String)]) -> String? {
        let s = currentSecrets
        for (k, v) in headers where k.lowercased() == "set-cookie" {
            let firstPart = v.split(separator: ";", maxSplits: 1).first.map(String.init) ?? ""
            let prefix = "\(Self.sessionCookieName)="
            if firstPart.hasPrefix(prefix) {
                let value = String(firstPart.dropFirst(prefix.count))
                if let parsed = parseValidSession(value, secrets: s, now: Date()) {
                    return deriveCSRFToken(epoch: parsed.epoch, sessionID: parsed.sessionID, secrets: s)
                }
            }
        }
        return nil
    }

    func verifyCSRF(_ req: WebHTTPRequest) -> Bool {
        guard let expected = csrfToken(for: req),
              let provided = req.headers["x-tfa-csrf"]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !provided.isEmpty else {
            return false
        }
        return constantTimeEquals(provided, expected)
    }

    func makeGateCookieHeader(entryToken: String) -> (String, String)? {
        let s = currentSecrets
        let trimmed = entryToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, constantTimeEquals(trimmed, s.entryToken) else {
            return nil
        }
        return gateCookieHeader(for: s)
    }

    func verifyLogin(
        gateToken: String?,
        totpCode: String,
        trustDevice: Bool,
        clientKey: String,
        now: Date = Date()
    ) -> Result<[(String, String)], LoginError> {
        let key = clientKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "unknown" : clientKey

        lock.lock()
        let s = self.secrets

        // 1. 滑动窗口限流检查
        if let lockedUntil = rateBuckets[key]?.lockedUntil, lockedUntil > now {
            let retryAfter = max(1, Int(ceil(lockedUntil.timeIntervalSince(now))))
            lock.unlock()
            return .failure(.rateLimited(retryAfter: retryAfter))
        }
        pruneOldFailures(for: key, now: now)
        lock.unlock()

        // 2. 第一因子（门禁串或已签发门禁 Cookie）
        guard let rawGate = gateToken?.trimmingCharacters(in: .whitespacesAndNewlines), !rawGate.isEmpty else {
            return .failure(.missingGate)
        }
        let expectedGateDigest = gateDigest(for: s)
        let gateOK = constantTimeEquals(rawGate, s.entryToken) || constantTimeEquals(rawGate, expectedGateDigest)
        if !gateOK {
            if let retryAfter = recordFailure(for: key, now: now) {
                return .failure(.rateLimited(retryAfter: retryAfter))
            }
            return .failure(.invalidGate)
        }

        // 3. 第二因子（TOTP 动态码，允许 ±1 个 30 秒时间窗口）
        guard TOTPGenerator.verify(code: totpCode, secretBase32: s.totpSecret, date: now, window: 1) else {
            if let retryAfter = recordFailure(for: key, now: now) {
                return .failure(.rateLimited(retryAfter: retryAfter))
            }
            return .failure(.invalidCode)
        }

        // 4. 校验通过：清除限流记录并签发 Gate + Session 双 Cookie
        clearFailures(for: key)
        let ttl = trustDevice ? Self.trustedSessionSeconds : Self.defaultSessionSeconds
        let sessionValue = makeSessionValue(secrets: s, ttl: ttl, now: now)
        let sessionHeader = (
            "Set-Cookie",
            "\(Self.sessionCookieName)=\(sessionValue); HttpOnly; SameSite=Lax; Path=/; Max-Age=\(ttl)"
        )
        return .success([gateCookieHeader(for: s), sessionHeader])
    }

    func clearSessionHeaders() -> [(String, String)] {
        [
            ("Set-Cookie", "\(Self.sessionCookieName)=; HttpOnly; SameSite=Lax; Path=/; Max-Age=0")
        ]
    }

    // MARK: - 内部签名与防爆破实现

    private struct ParsedSession {
        let epoch: Int
        let expiry: Int64
        let sessionID: String
    }

    private func gateCookieHeader(for s: WebWorkbenchSecrets) -> (String, String) {
        let digest = gateDigest(for: s)
        return (
            "Set-Cookie",
            "\(Self.gateCookieName)=\(digest); HttpOnly; SameSite=Lax; Path=/; Max-Age=\(Self.gateCookieSeconds)"
        )
    }

    private func gateDigest(for s: WebWorkbenchSecrets) -> String {
        hmacHex(key: signingKey(from: s), message: "gate:v1:\(s.entryToken)")
    }

    private func makeSessionValue(secrets s: WebWorkbenchSecrets, ttl: Int, now: Date) -> String {
        let exp = Int64(floor(now.timeIntervalSince1970)) + Int64(ttl)
        let sid = hexEncode(randomBytes(count: 16))
        let payload = "v1|\(s.sessionEpoch)|\(exp)|\(sid)"
        let encoded = base64URLEncode(Data(payload.utf8))
        let sig = hmacHex(key: signingKey(from: s), message: "sess:v1:\(encoded)")
        return "\(encoded).\(sig)"
    }

    private func parseValidSession(_ raw: String, secrets s: WebWorkbenchSecrets, now: Date) -> ParsedSession? {
        let parts = raw.split(separator: ".", maxSplits: 1)
        guard parts.count == 2 else { return nil }
        let encoded = String(parts[0])
        let providedSig = String(parts[1])
        let expectedSig = hmacHex(key: signingKey(from: s), message: "sess:v1:\(encoded)")
        guard constantTimeEquals(providedSig, expectedSig),
              let payloadData = base64URLDecode(encoded),
              let payload = String(data: payloadData, encoding: .utf8) else {
            return nil
        }
        let fields = payload.split(separator: "|", omittingEmptySubsequences: false)
        guard fields.count == 4,
              fields[0] == "v1",
              let epoch = Int(fields[1]),
              let exp = Int64(fields[2]) else {
            return nil
        }
        let sid = String(fields[3])
        guard !sid.isEmpty,
              epoch == s.sessionEpoch,
              exp > Int64(floor(now.timeIntervalSince1970)) else {
            return nil
        }
        return ParsedSession(epoch: epoch, expiry: exp, sessionID: sid)
    }

    private func deriveCSRFToken(epoch: Int, sessionID: String, secrets s: WebWorkbenchSecrets) -> String {
        let full = hmacHex(key: signingKey(from: s), message: "csrf:v1:\(epoch):\(sessionID)")
        return String(full.prefix(32))
    }

    private func signingKey(from s: WebWorkbenchSecrets) -> SymmetricKey {
        if let raw = hexDecode(s.signingKeyHex), !raw.isEmpty {
            return SymmetricKey(data: raw)
        }
        let digest = SHA256.hash(data: Data(s.signingKeyHex.utf8))
        return SymmetricKey(data: Data(digest))
    }

    private func pruneOldFailures(for key: String, now: Date) {
        guard var bucket = rateBuckets[key] else { return }
        let cutoff = now.addingTimeInterval(-Self.rateWindowSeconds)
        bucket.failures.removeAll { $0 < cutoff }
        if let locked = bucket.lockedUntil, locked <= now {
            bucket.lockedUntil = nil
        }
        if bucket.failures.isEmpty && bucket.lockedUntil == nil {
            rateBuckets.removeValue(forKey: key)
        } else {
            rateBuckets[key] = bucket
        }
    }

    private func recordFailure(for key: String, now: Date) -> Int? {
        lock.lock()
        defer { lock.unlock() }
        pruneOldFailures(for: key, now: now)
        var bucket = rateBuckets[key] ?? RateBucket()
        bucket.failures.append(now)
        if bucket.failures.count >= Self.maxFailuresInWindow {
            bucket.lockedUntil = now.addingTimeInterval(Self.lockoutSeconds)
            rateBuckets[key] = bucket
            return Int(Self.lockoutSeconds)
        }
        rateBuckets[key] = bucket
        return nil
    }

    private func clearFailures(for key: String) {
        lock.lock()
        rateBuckets.removeValue(forKey: key)
        lock.unlock()
    }
}

// MARK: - 密码学辅助（零外部依赖）

private func randomBytes(count: Int) -> Data {
    var bytes = [UInt8](repeating: 0, count: count)
    let status = SecRandomCopyBytes(kSecRandomDefault, count, &bytes)
    if status != errSecSuccess {
        for i in 0..<count {
            bytes[i] = UInt8.random(in: 0...255)
        }
    }
    return Data(bytes)
}

private func hmacHex(key: SymmetricKey, message: String) -> String {
    let mac = HMAC<SHA256>.authenticationCode(for: Data(message.utf8), using: key)
    return hexEncode(Data(mac))
}

private func hexEncode(_ data: Data) -> String {
    let digits = Array("0123456789abcdef".utf8)
    var out = [UInt8]()
    out.reserveCapacity(data.count * 2)
    for b in data {
        out.append(digits[Int(b >> 4)])
        out.append(digits[Int(b & 0x0F)])
    }
    return String(decoding: out, as: UTF8.self)
}

private func hexDecode(_ hex: String) -> Data? {
    let bytes = Array(hex.utf8)
    guard bytes.count >= 2, bytes.count % 2 == 0 else { return nil }
    var out = Data()
    out.reserveCapacity(bytes.count / 2)
    func nibble(_ c: UInt8) -> UInt8? {
        switch c {
        case 48...57: return c - 48
        case 65...70: return c - 65 + 10
        case 97...102: return c - 97 + 10
        default: return nil
        }
    }
    var i = 0
    while i < bytes.count {
        guard let hi = nibble(bytes[i]), let lo = nibble(bytes[i + 1]) else { return nil }
        out.append((hi << 4) | lo)
        i += 2
    }
    return out
}

private func base64URLEncode(_ data: Data) -> String {
    data.base64EncodedString()
        .replacingOccurrences(of: "+", with: "-")
        .replacingOccurrences(of: "/", with: "_")
        .replacingOccurrences(of: "=", with: "")
}

private func base64URLDecode(_ string: String) -> Data? {
    var s = string
        .replacingOccurrences(of: "-", with: "+")
        .replacingOccurrences(of: "_", with: "/")
    let rem = s.count % 4
    if rem > 0 {
        s.append(String(repeating: "=", count: 4 - rem))
    }
    return Data(base64Encoded: s)
}

private func constantTimeEquals(_ a: String, _ b: String) -> Bool {
    let ab = Array(a.utf8)
    let bb = Array(b.utf8)
    var diff: UInt8 = ab.count == bb.count ? 0 : 1
    let n = min(ab.count, bb.count)
    for i in 0..<n {
        diff |= ab[i] ^ bb[i]
    }
    return diff == 0
}
