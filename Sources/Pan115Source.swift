import Foundation
import Security

// MARK: - 115 网盘配置与凭证存储（Keychain + UserDefaults）
//
// 安全纪律：绝不硬编码任何 Cookie / Token；全部凭证运行时通过扫码或手动粘贴写入 Keychain。
// 线程纪律：与 AbsConfig 一致，不标 @MainActor（BookSource 方法会在后台线程执行）；
// 对 @Published 属性的修改统一派发到主线程，内部快照用 NSLock 保护。

enum Pan115Keychain {
    private static let service = "com.xmd.mytingshu.pan115"
    private static let account = "cookie_v1"

    static func loadCookie() -> String {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        guard status == errSecSuccess,
              let data = result as? Data,
              let str = String(data: data, encoding: .utf8) else {
            return ""
        }
        return str
    }

    static func saveCookie(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            clearCookie()
            return
        }
        let data = Data(trimmed.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var item = query
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        SecItemAdd(item as CFDictionary, nil)
    }

    static func clearCookie() {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

final class Pan115Config: ObservableObject {
    static let shared = Pan115Config()

    private let lock = NSLock()
    private var cookieSnapshot: String
    private var rootCidSnapshot: String
    private var loginAppSnapshot: String
    private var userNameSnapshot: String

    @Published private(set) var cookie: String
    @Published var rootCid: String {
        didSet {
            let normalized = Self.normalizeCid(rootCid)
            lock.lock()
            rootCidSnapshot = normalized
            lock.unlock()
            UserDefaults.standard.set(normalized, forKey: "pan115_root_cid_v1")
        }
    }
    @Published var loginApp: String {
        didSet {
            lock.lock()
            loginAppSnapshot = loginApp
            lock.unlock()
            UserDefaults.standard.set(loginApp, forKey: "pan115_login_app_v1")
        }
    }
    @Published private(set) var userName: String

    private init() {
        let savedCookie = Pan115Keychain.loadCookie()
        let savedCid = Self.normalizeCid(UserDefaults.standard.string(forKey: "pan115_root_cid_v1") ?? "0")
        let savedApp = UserDefaults.standard.string(forKey: "pan115_login_app_v1") ?? "tv"
        let savedUser = UserDefaults.standard.string(forKey: "pan115_user_name_v1") ?? ""

        self.cookie = savedCookie
        self.cookieSnapshot = savedCookie
        self.rootCid = savedCid
        self.rootCidSnapshot = savedCid
        self.loginApp = savedApp
        self.loginAppSnapshot = savedApp
        self.userName = savedUser
        self.userNameSnapshot = savedUser
    }

    static func normalizeCid(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "0" }
        // 允许用户输入完整网页链接如 https://115.com/?cid=123456&mode=wangpan
        if let extracted = trimmed.firstMatch(#"[?&]cid=(\d+)"#) {
            return extracted
        }
        return trimmed
    }

    func currentCookie() -> String {
        lock.lock()
        defer { lock.unlock() }
        return cookieSnapshot
    }

    func currentRootCid() -> String {
        lock.lock()
        defer { lock.unlock() }
        return rootCidSnapshot.isEmpty ? "0" : rootCidSnapshot
    }

    func currentLoginApp() -> String {
        lock.lock()
        defer { lock.unlock() }
        return loginAppSnapshot.isEmpty ? "tv" : loginAppSnapshot
    }

    var hasValidCookie: Bool {
        let pairs = Self.parseCookiePairs(currentCookie())
        return !(pairs["UID"] ?? "").isEmpty &&
               !(pairs["CID"] ?? "").isEmpty &&
               !(pairs["SEID"] ?? "").isEmpty
    }

    var accountSummary: String {
        let pairs = Self.parseCookiePairs(currentCookie())
        guard let uid = pairs["UID"], !uid.isEmpty else { return "未登录" }
        let shortUid = uid.split(separator: "_").first.map(String.init) ?? uid
        let name = lock.sync { userNameSnapshot }
        if !name.isEmpty {
            return "\(name) (UID: \(shortUid))"
        }
        return "UID: \(shortUid)"
    }

    func updateCookie(_ raw: String, userName: String? = nil) {
        let normalized = Self.formatNormalizedCookie(raw)
        Pan115Keychain.saveCookie(normalized)
        lock.lock()
        cookieSnapshot = normalized
        if let userName {
            userNameSnapshot = userName
            UserDefaults.standard.set(userName, forKey: "pan115_user_name_v1")
        }
        lock.unlock()

        Pan115API.shared.invalidateCaches()

        let applyMain = {
            self.cookie = normalized
            if let userName { self.userName = userName }
        }
        if Thread.isMainThread {
            applyMain()
        } else {
            DispatchQueue.main.async(execute: applyMain)
        }
    }

    func updateRootCid(_ cid: String) {
        let normalized = Self.normalizeCid(cid)
        lock.lock()
        rootCidSnapshot = normalized
        lock.unlock()
        UserDefaults.standard.set(normalized, forKey: "pan115_root_cid_v1")
        Pan115API.shared.invalidateCaches()

        let applyMain = { self.rootCid = normalized }
        if Thread.isMainThread {
            applyMain()
        } else {
            DispatchQueue.main.async(execute: applyMain)
        }
    }

    func clearCredentials() {
        Pan115Keychain.clearCookie()
        lock.lock()
        cookieSnapshot = ""
        userNameSnapshot = ""
        lock.unlock()
        UserDefaults.standard.removeObject(forKey: "pan115_user_name_v1")
        Pan115API.shared.invalidateCaches()

        let applyMain = {
            self.cookie = ""
            self.userName = ""
        }
        if Thread.isMainThread {
            applyMain()
        } else {
            DispatchQueue.main.async(execute: applyMain)
        }
    }

    /// 解析任意格式的 Cookie 字符串，兼容粘贴多行、`Cookie:` 前缀
    static func parseCookiePairs(_ raw: String) -> [String: String] {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if text.lowercased().hasPrefix("cookie:") {
            text = String(text.dropFirst("cookie:".count))
        }
        text = text.replacingOccurrences(of: "\r\n", with: ";")
            .replacingOccurrences(of: "\n", with: ";")
        var dict: [String: String] = [:]
        for part in text.split(separator: ";") {
            let trimmed = part.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let eq = trimmed.firstIndex(of: "=") else { continue }
            let key = String(trimmed[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
            let val = String(trimmed[trimmed.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
            guard !key.isEmpty, !val.isEmpty else { continue }
            // 标准化常见 115 认证键大小写
            let upper = key.uppercased()
            if ["UID", "CID", "SEID", "KID"].contains(upper) {
                dict[upper] = val
            } else {
                dict[key] = val
            }
        }
        return dict
    }

    static func formatNormalizedCookie(_ raw: String) -> String {
        let pairs = parseCookiePairs(raw)
        if pairs.isEmpty { return "" }
        let priority = ["UID", "CID", "SEID", "KID"]
        var ordered: [String] = []
        for k in priority {
            if let v = pairs[k] { ordered.append("\(k)=\(v)") }
        }
        for k in pairs.keys.sorted() where !priority.contains(k) {
            if let v = pairs[k] { ordered.append("\(k)=\(v)") }
        }
        return ordered.joined(separator: "; ")
    }

    static func buildCookieString(from dict: [String: String]) -> String {
        let priority = ["UID", "CID", "SEID", "KID"]
        var ordered: [String] = []
        for k in priority {
            if let v = dict[k], !v.isEmpty { ordered.append("\(k)=\(v)") }
        }
        for k in dict.keys.sorted() where !priority.contains(k) {
            if let v = dict[k], !v.isEmpty { ordered.append("\(k)=\(v)") }
        }
        return ordered.joined(separator: "; ")
    }
}

private extension NSLock {
    func sync<T>(_ body: () -> T) -> T {
        lock()
        defer { unlock() }
        return body()
    }
}

// MARK: - 115 诊断日志（记录主通道/兜底通道错误，便于设置页排查）

final class Pan115DiagLog: ObservableObject {
    static let shared = Pan115DiagLog()
    private let lock = NSLock()
    private var buffer: [String] = []
    @Published private(set) var entries: [String] = []

    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    func record(_ message: String) {
        let line = "[\(formatter.string(from: Date()))] \(message)"
        let snapshot = lock.sync { () -> [String] in
            buffer.insert(line, at: 0)
            if buffer.count > 30 { buffer = Array(buffer.prefix(30)) }
            return buffer
        }

        let apply = { self.entries = snapshot }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }

    func clear() {
        lock.sync { buffer.removeAll() }
        let apply = { self.entries = [] }
        if Thread.isMainThread {
            apply()
        } else {
            DispatchQueue.main.async(execute: apply)
        }
    }
}

// MARK: - 纯 Swift 大整数（用于 1024-bit RSA 模幂，零第三方依赖）

private struct Pan115BigUInt {
    /// little-endian UInt32 limbs
    private(set) var limbs: [UInt32]

    init(limbs: [UInt32]) {
        var copy = limbs
        while copy.count > 1 && copy.last == 0 { copy.removeLast() }
        self.limbs = copy.isEmpty ? [0] : copy
    }

    init(bigEndianBytes bytes: [UInt8]) {
        var result: [UInt32] = []
        var idx = bytes.count
        while idx > 0 {
            let start = max(0, idx - 4)
            var val: UInt32 = 0
            for i in start..<idx {
                val = (val << 8) | UInt32(bytes[i])
            }
            result.append(val)
            idx = start
        }
        self.init(limbs: result)
    }

    init?(hex: String) {
        let clean = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        guard clean.count % 2 == 0, !clean.isEmpty else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(clean.count / 2)
        var i = clean.startIndex
        while i < clean.endIndex {
            let next = clean.index(i, offsetBy: 2)
            guard let b = UInt8(clean[i..<next], radix: 16) else { return nil }
            bytes.append(b)
            i = next
        }
        self.init(bigEndianBytes: bytes)
    }

    var bitLength: Int {
        if limbs.count == 1 && limbs[0] == 0 { return 0 }
        let top = limbs[limbs.count - 1]
        return (limbs.count - 1) * 32 + (32 - top.leadingZeroBitCount)
    }

    func toBigEndianBytes(paddedTo length: Int? = nil) -> [UInt8] {
        var raw: [UInt8] = []
        raw.reserveCapacity(limbs.count * 4)
        for limb in limbs.reversed() {
            raw.append(UInt8((limb >> 24) & 0xff))
            raw.append(UInt8((limb >> 16) & 0xff))
            raw.append(UInt8((limb >> 8) & 0xff))
            raw.append(UInt8(limb & 0xff))
        }
        while raw.count > 1 && raw[0] == 0 { raw.removeFirst() }
        if raw.count == 1 && raw[0] == 0 { raw = [] }
        if let length {
            if raw.count < length {
                return Array(repeating: 0, count: length - raw.count) + raw
            } else if raw.count > length {
                return Array(raw.suffix(length))
            }
        }
        return raw
    }

    static func compare(_ a: Pan115BigUInt, _ b: Pan115BigUInt) -> Int {
        if a.limbs.count != b.limbs.count {
            return a.limbs.count < b.limbs.count ? -1 : 1
        }
        for i in stride(from: a.limbs.count - 1, through: 0, by: -1) {
            if a.limbs[i] != b.limbs[i] {
                return a.limbs[i] < b.limbs[i] ? -1 : 1
            }
        }
        return 0
    }

    static func subtract(_ a: Pan115BigUInt, _ b: Pan115BigUInt) -> Pan115BigUInt {
        var res = Array(repeating: UInt32(0), count: a.limbs.count)
        var borrow: Int64 = 0
        for i in 0..<a.limbs.count {
            let av = Int64(a.limbs[i])
            let bv = i < b.limbs.count ? Int64(b.limbs[i]) : 0
            var diff = av - bv - borrow
            if diff < 0 {
                diff += (1 << 32)
                borrow = 1
            } else {
                borrow = 0
            }
            res[i] = UInt32(diff)
        }
        return Pan115BigUInt(limbs: res)
    }

    static func multiply(_ a: Pan115BigUInt, _ b: Pan115BigUInt) -> Pan115BigUInt {
        var res = Array(repeating: UInt32(0), count: a.limbs.count + b.limbs.count)
        for i in 0..<a.limbs.count {
            var carry: UInt64 = 0
            let ai = UInt64(a.limbs[i])
            for j in 0..<b.limbs.count {
                let prod = ai * UInt64(b.limbs[j]) + UInt64(res[i + j]) + carry
                res[i + j] = UInt32(prod & 0xffffffff)
                carry = prod >> 32
            }
            var k = i + b.limbs.count
            while carry > 0 {
                let s = UInt64(res[k]) + carry
                res[k] = UInt32(s & 0xffffffff)
                carry = s >> 32
                k += 1
            }
        }
        return Pan115BigUInt(limbs: res)
    }

    private mutating func shiftLeftOneInPlace() {
        var carry: UInt32 = 0
        for i in 0..<limbs.count {
            let v = (UInt64(limbs[i]) << 1) | UInt64(carry)
            limbs[i] = UInt32(v & 0xffffffff)
            carry = UInt32(v >> 32)
        }
        if carry > 0 { limbs.append(carry) }
    }

    static func modulo(_ a: Pan115BigUInt, _ m: Pan115BigUInt) -> Pan115BigUInt {
        if compare(a, m) < 0 { return a }
        var r = Pan115BigUInt(limbs: [0])
        let bits = a.bitLength
        for i in stride(from: bits - 1, through: 0, by: -1) {
            r.shiftLeftOneInPlace()
            let bit = (a.limbs[i / 32] >> (i % 32)) & 1
            if bit == 1 { r.limbs[0] |= 1 }
            if compare(r, m) >= 0 {
                r = subtract(r, m)
            }
        }
        return r
    }

    static func modExp(_ base: Pan115BigUInt, exponent: UInt32, modulus: Pan115BigUInt) -> Pan115BigUInt {
        var result = Pan115BigUInt(limbs: [1])
        var cur = modulo(base, modulus)
        var e = exponent
        while e > 0 {
            if (e & 1) == 1 {
                result = modulo(multiply(result, cur), modulus)
            }
            e >>= 1
            if e > 0 {
                cur = modulo(multiply(cur, cur), modulus)
            }
        }
        return result
    }
}

// MARK: - 115 M115 加解密协议（对应 proapi.115.com/app/chrome/downurl）

enum Pan115Crypto {
    private static let rsaModulusHex =
        "8686980c0f5a24c4b9d43020cd2c22703ff3f450756529058b1cf88f09b86021" +
        "36477198a6e2683149659bd122c33592fdb5ad47944ad1ea4d36c6b172aad633" +
        "8c3bb6ac6227502d010993ac967d1aef00f0c8e038de2e4d3bc2ec368af2e9f1" +
        "0a6f1eda4f7262f136420c07c331b871bf139f74f3010e3c4fe57df3afb71683"
    private static let rsaExponent: UInt32 = 0x10001
    private static let modulus = Pan115BigUInt(hex: rsaModulusHex)!
    private static let keyLength = 128

    private static let xorKeySeed: [UInt8] = [
        0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a,
        0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8,
        0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4,
        0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
        0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86,
        0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
        0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd,
        0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
        0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e,
        0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
        0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34,
        0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
        0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59,
        0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
        0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77,
        0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
        0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b,
        0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5
    ]

    private static let xorClientKey: [UInt8] = [
        0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18,
        0x4c, 0x01, 0x3f, 0x46
    ]

    static func generateKey() -> [UInt8] {
        randomBytes(count: 16)
    }

    static func encode(input: Data, key: [UInt8]) -> String {
        var payload = Array(input)
        xorTransform(&payload, key: xorDeriveKey(seed: key, size: 4))
        payload.reverse()
        xorTransform(&payload, key: xorClientKey)

        var buf = [UInt8]()
        buf.reserveCapacity(16 + payload.count)
        buf.append(contentsOf: key.prefix(16))
        buf.append(contentsOf: payload)

        let encrypted = rsaEncrypt(buf)
        return Data(encrypted).base64EncodedString()
    }

    static func decode(input: String, key: [UInt8]) throws -> Data {
        guard let raw = Data(base64Encoded: input, options: .ignoreUnknownCharacters) else {
            throw SourceError.parse("M115 响应 Base64 解码失败")
        }
        let decrypted = rsaDecrypt(Array(raw))
        guard decrypted.count > 16 else {
            throw SourceError.parse("M115 RSA 解密长度不足（\(decrypted.count) 字节）")
        }
        let respSeed = Array(decrypted[0..<16])
        var payload = Array(decrypted[16...])
        xorTransform(&payload, key: xorDeriveKey(seed: respSeed, size: 12))
        payload.reverse()
        xorTransform(&payload, key: xorDeriveKey(seed: key, size: 4))
        return Data(payload)
    }

    private static func xorDeriveKey(seed: [UInt8], size: Int) -> [UInt8] {
        var out = Array(repeating: UInt8(0), count: size)
        for i in 0..<size {
            let sum = (UInt16(seed[i]) + UInt16(xorKeySeed[size * i])) & 0xff
            out[i] = UInt8(sum) ^ xorKeySeed[size * (size - i - 1)]
        }
        return out
    }

    private static func xorTransform(_ data: inout [UInt8], key: [UInt8]) {
        guard !data.isEmpty, !key.isEmpty else { return }
        let mod = data.count % 4
        if mod > 0 {
            for i in 0..<mod {
                data[i] ^= key[i % key.count]
            }
        }
        for i in mod..<data.count {
            data[i] ^= key[(i - mod) % key.count]
        }
    }

    private static func rsaEncrypt(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var offset = 0
        let maxSlice = keyLength - 11
        while offset < input.count {
            let len = min(maxSlice, input.count - offset)
            let slice = Array(input[offset..<(offset + len)])
            out.append(contentsOf: rsaEncryptSlice(slice))
            offset += len
        }
        return out
    }

    private static func rsaEncryptSlice(_ slice: [UInt8]) -> [UInt8] {
        let padSize = keyLength - slice.count - 3
        let padRaw = randomBytes(count: padSize)
        var block = Array(repeating: UInt8(0), count: keyLength)
        block[0] = 0
        block[1] = 2
        for i in 0..<padSize {
            block[2 + i] = (padRaw[i] % 0xff) + 0x01
        }
        block[padSize + 2] = 0
        for i in 0..<slice.count {
            block[padSize + 3 + i] = slice[i]
        }
        let m = Pan115BigUInt(bigEndianBytes: block)
        let c = Pan115BigUInt.modExp(m, exponent: rsaExponent, modulus: modulus)
        return c.toBigEndianBytes(paddedTo: keyLength)
    }

    private static func rsaDecrypt(_ input: [UInt8]) -> [UInt8] {
        var out: [UInt8] = []
        var offset = 0
        while offset < input.count {
            let len = min(keyLength, input.count - offset)
            let slice = Array(input[offset..<(offset + len)])
            let c = Pan115BigUInt(bigEndianBytes: slice)
            let p = Pan115BigUInt.modExp(c, exponent: rsaExponent, modulus: modulus)
            let bytes = p.toBigEndianBytes()
            if let sep = bytes.dropFirst().firstIndex(of: 0) {
                let start = bytes.index(after: sep)
                out.append(contentsOf: bytes[start...])
            }
            offset += len
        }
        return out
    }

    private static func randomBytes(count: Int) -> [UInt8] {
        guard count > 0 else { return [] }
        var bytes = Array(repeating: UInt8(0), count: count)
        if SecRandomCopyBytes(kSecRandomDefault, count, &bytes) == errSecSuccess {
            return bytes
        }
        for i in 0..<count {
            bytes[i] = UInt8.random(in: 0...255)
        }
        return bytes
    }
}

// MARK: - 115 API 模型与网络客户端

struct Pan115QRSession {
    let uid: String
    let time: Int64
    let sign: String
    let qrcodeContent: String
}

enum Pan115QRState {
    case waiting
    case scanned
    case allowed
    case expired
    case canceled
}

struct Pan115Item: Sendable {
    let fid: String
    let cid: String
    let pid: String
    let name: String
    let pickCode: String
    let ext: String
    let size: Int64
    let thumbURL: String

    var isDirectory: Bool { fid.isEmpty }

    var effectiveExtension: String {
        if let dot = name.lastIndex(of: ".") {
            let after = name[name.index(after: dot)...]
            if !after.isEmpty && !after.contains("/") {
                return after.lowercased()
            }
        }
        return ext.lowercased()
    }

    var isAudio: Bool {
        !isDirectory && Pan115Item.audioExtensions.contains(effectiveExtension)
    }

    var isCoverImage: Bool {
        !isDirectory && Pan115Item.coverFileNames.contains(name.lowercased())
    }

    static let audioExtensions: Set<String> = ["mp3", "m4a", "flac", "wav", "ogg", "aac", "opus"]
    static let coverFileNames: Set<String> = [
        "cover.jpg", "cover.jpeg", "cover.png",
        "folder.jpg", "folder.jpeg", "folder.png"
    ]
}

final class Pan115API {
    static let shared = Pan115API()

    /// 全链路统一桌面 UA（请求接口与播放器透传必须严格一致，防 403）
    static let userAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) 115Browser/27.0.0"

    private let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 25
        cfg.timeoutIntervalForResource = 60
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private let cacheLock = NSLock()
    private var dirCache: [String: (fetchedAt: Date, items: [Pan115Item])] = [:]
    private let dirCacheTTL: TimeInterval = 180

    private let headerLock = NSLock()
    private var playbackCookies: [String: String] = [:]

    private init() {}

    func invalidateCaches() {
        cacheLock.lock()
        dirCache.removeAll()
        cacheLock.unlock()
        headerLock.lock()
        playbackCookies.removeAll()
        headerLock.unlock()
    }

    func cachedItems(for cid: String) -> [Pan115Item]? {
        cacheLock.lock()
        defer { cacheLock.unlock() }
        guard let hit = dirCache[cid], Date().timeIntervalSince(hit.fetchedAt) < dirCacheTTL else {
            return nil
        }
        return hit.items
    }

    func cookieHeaderForPlayback(pickCode: String) -> String {
        headerLock.lock()
        let perFile = playbackCookies[pickCode]
        headerLock.unlock()
        return perFile ?? Pan115Config.shared.currentCookie()
    }

    // MARK: - 登录：TV 扫码（默认）/ 兜底应用类型

    func startQRCode() async throws -> Pan115QRSession {
        let (data, http) = try await rawRequest("https://qrcodeapi.115.com/api/1.0/web/1.0/token", includeAuthCookie: false)
        guard http.statusCode == 200 else { throw SourceError.http(http.statusCode, "qrcodeapi token") }
        let obj = try parseJSON(data, context: "获取二维码")
        guard isStateSuccess(obj["state"]),
              let payload = obj["data"] as? [String: Any] else {
            throw SourceError.message(extractErrorMessage(obj) ?? "获取 115 登录二维码失败")
        }
        let uid = anyString(payload["uid"])
        let sign = anyString(payload["sign"])
        let qrcode = anyString(payload["qrcode"])
        let timeVal = Int64(anyString(payload["time"])) ?? Int64(Date().timeIntervalSince1970)
        guard !uid.isEmpty, !qrcode.isEmpty else {
            throw SourceError.parse("二维码接口缺少 uid 或 qrcode 字段")
        }
        return Pan115QRSession(uid: uid, time: timeVal, sign: sign, qrcodeContent: qrcode)
    }

    func checkQRCodeStatus(session qr: Pan115QRSession) async throws -> Pan115QRState {
        let ts = Int64(Date().timeIntervalSince1970 * 1000)
        var comps = URLComponents(string: "https://qrcodeapi.115.com/get/status/")!
        comps.queryItems = [
            URLQueryItem(name: "uid", value: qr.uid),
            URLQueryItem(name: "time", value: String(qr.time)),
            URLQueryItem(name: "sign", value: qr.sign),
            URLQueryItem(name: "_", value: String(ts))
        ]
        let (data, http) = try await rawRequest(comps.url!.absoluteString, includeAuthCookie: false)
        guard http.statusCode == 200 else { throw SourceError.http(http.statusCode, "qrcodeapi status") }
        let obj = try parseJSON(data, context: "轮询扫码状态")
        guard isStateSuccess(obj["state"]),
              let payload = obj["data"] as? [String: Any] else {
            throw SourceError.message(extractErrorMessage(obj) ?? "轮询扫码状态失败")
        }
        let statusCode = Int(anyString(payload["status"])) ?? 0
        switch statusCode {
        case 0: return .waiting
        case 1: return .scanned
        case 2: return .allowed
        case -1: return .expired
        case -2: return .canceled
        default: return .waiting
        }
    }

    func exchangeQRCode(session qr: Pan115QRSession, app: String) async throws -> (cookie: String, userName: String) {
        let targetApp = app.isEmpty ? "tv" : app
        let urlString = "https://passportapi.115.com/app/1.0/\(targetApp)/1.0/login/qrcode"
        let body = formEncode(["account": qr.uid, "app": targetApp])
        let (data, http) = try await rawRequest(urlString, method: "POST", formBody: body, includeAuthCookie: false)
        guard http.statusCode == 200 else { throw SourceError.http(http.statusCode, urlString) }

        let obj = try parseJSON(data, context: "换取 Cookie")
        guard isStateSuccess(obj["state"]),
              let payload = obj["data"] as? [String: Any] else {
            throw SourceError.message(extractErrorMessage(obj) ?? "扫码登录换取凭证失败")
        }

        var cookiePairs: [String: String] = [:]
        if let cookieObj = payload["cookie"] as? [String: Any] {
            for (k, v) in cookieObj {
                let s = anyString(v)
                if !s.isEmpty { cookiePairs[k.uppercased()] = s }
            }
        }
        // 同步兜底提取响应 Set-Cookie
        if let respURL = http.url {
            var strHeaders: [String: String] = [:]
            for (k, v) in http.allHeaderFields {
                if let ks = k as? String, let vs = v as? String {
                    strHeaders[ks] = vs
                }
            }
            for c in HTTPCookie.cookies(withResponseHeaderFields: strHeaders, for: respURL) {
                let upper = c.name.uppercased()
                if ["UID", "CID", "SEID", "KID"].contains(upper), !c.value.isEmpty {
                    cookiePairs[upper] = cookiePairs[upper] ?? c.value
                } else if !c.value.isEmpty {
                    cookiePairs[c.name] = cookiePairs[c.name] ?? c.value
                }
            }
        }

        let cookieStr = Pan115Config.buildCookieString(from: cookiePairs)
        guard !(cookiePairs["UID"] ?? "").isEmpty,
              !(cookiePairs["CID"] ?? "").isEmpty,
              !(cookiePairs["SEID"] ?? "").isEmpty else {
            throw SourceError.parse("登录成功但未返回完整的 UID/CID/SEID Cookie")
        }
        let userName = anyString(payload["user_name"])
        return (cookieStr, userName)
    }

    // MARK: - 目录浏览（强制分页 + 限流延迟 + 短期缓存）

    func listPage(cid: String, offset: Int, limit: Int = 1150, useNatsortHost: Bool = false) async throws -> (items: [Pan115Item], totalCount: Int) {
        try ensureLoggedIn()
        try Task.checkCancellation()
        let targetCid = cid.isEmpty ? "0" : cid
        let baseURL = useNatsortHost ? "https://aps.115.com/natsort/files.php" : "https://webapi.115.com/files"
        var comps = URLComponents(string: baseURL)!
        comps.queryItems = [
            URLQueryItem(name: "aid", value: "1"),
            URLQueryItem(name: "cid", value: targetCid),
            URLQueryItem(name: "o", value: "file_name"),
            URLQueryItem(name: "asc", value: "1"),
            URLQueryItem(name: "offset", value: String(max(0, offset))),
            URLQueryItem(name: "show_dir", value: "1"),
            URLQueryItem(name: "limit", value: String(min(1150, max(1, limit)))),
            URLQueryItem(name: "snap", value: "0"),
            URLQueryItem(name: "natsort", value: useNatsortHost ? "1" : "0"),
            URLQueryItem(name: "record_open_time", value: "1"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "fc_mix", value: "0")
        ]

        let (data, http) = try await rawRequest(comps.url!.absoluteString, includeAuthCookie: true)
        guard http.statusCode == 200 else { throw SourceError.http(http.statusCode, baseURL) }
        let obj = try parseJSON(data, context: "读取 115 目录")

        // 115 某些目录默认开启了自然排序，webapi.115.com/files 会返回 errNo=20130827，自动切 aps.115.com 重试
        let errNo = Int(anyString(obj["errNo"])) ?? Int(anyString(obj["errno"])) ?? 0
        if errNo == 20130827 && !useNatsortHost {
            return try await listPage(cid: targetCid, offset: offset, limit: limit, useNatsortHost: true)
        }

        try checkAPIStatus(obj, context: "读取目录(cid=\(targetCid))")

        let returnedCid = anyString(obj["cid"])
        if !returnedCid.isEmpty && returnedCid != targetCid {
            throw SourceError.message("115 目录不存在或已被移动（目标 cid=\(targetCid)）")
        }

        let count = Int(anyString(obj["count"])) ?? 0
        let rawList = (obj["data"] as? [[String: Any]]) ?? []
        let items = rawList.compactMap { parseItem($0) }
        return (items, count)
    }

    /// 分页拉取全部文件/文件夹，突破单页 1150 上限，页间强制等待 420ms 防风控。
    func listAll(cid: String, forceRefresh: Bool = false) async throws -> [Pan115Item] {
        let targetCid = cid.isEmpty ? "0" : cid
        if !forceRefresh, let cached = cachedItems(for: targetCid) {
            return cached
        }

        let pageSize = 1150
        let maxPages = 40
        var offset = 0
        var pageIndex = 0
        var all: [Pan115Item] = []

        while pageIndex < maxPages {
            try Task.checkCancellation()
            if offset > 0 {
                // 350ms～500ms 延迟，防高频分页触发风控
                try await Task.sleep(nanoseconds: 420_000_000)
            }
            let (pageItems, totalCount) = try await listPage(cid: targetCid, offset: offset, limit: pageSize)
            all.append(contentsOf: pageItems)
            pageIndex += 1
            if pageItems.isEmpty { break }
            offset += pageItems.count
            if offset >= totalCount { break }
        }

        cacheLock.lock()
        dirCache[targetCid] = (Date(), all)
        cacheLock.unlock()
        return all
    }

    // MARK: - 搜索

    func search(keyword: String, cid: String, page: Int = 1, limit: Int = 50) async throws -> [Pan115Item] {
        try ensureLoggedIn()
        let targetCid = cid.isEmpty ? "0" : cid
        let offset = max(0, (page - 1) * limit)
        var comps = URLComponents(string: "https://webapi.115.com/files/search")!
        comps.queryItems = [
            URLQueryItem(name: "aid", value: "1"),
            URLQueryItem(name: "cid", value: targetCid),
            URLQueryItem(name: "search_value", value: keyword),
            URLQueryItem(name: "offset", value: String(offset)),
            URLQueryItem(name: "limit", value: String(limit)),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "count_folders", value: "1"),
            URLQueryItem(name: "o", value: "file_name"),
            URLQueryItem(name: "asc", value: "1")
        ]
        let (data, http) = try await rawRequest(comps.url!.absoluteString, includeAuthCookie: true)
        guard http.statusCode == 200 else { throw SourceError.http(http.statusCode, "webapi.115.com/files/search") }
        let obj = try parseJSON(data, context: "搜索 115 文件")
        try checkAPIStatus(obj, context: "搜索")
        let rawList = (obj["data"] as? [[String: Any]]) ?? []
        return rawList.compactMap { parseItem($0) }
    }

    // MARK: - 播放直链提取（双通道 + 响应 Cookie 合并）

    func resolveDownloadURL(pickCode: String) async throws -> URL {
        try ensureLoggedIn()
        guard !pickCode.isEmpty else { throw SourceError.badURL("115 pick_code 为空") }

        var primaryErrorText = ""
        do {
            let (url, mergedCookie) = try await resolveViaM115(pickCode: pickCode)
            savePlaybackCookie(mergedCookie, for: pickCode)
            return url
        } catch {
            primaryErrorText = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            Pan115DiagLog.shared.record("主通道 proapi 失败(\(pickCode))：\(primaryErrorText)，切换兜底通道")
        }

        do {
            let (url, mergedCookie) = try await resolveViaWebDownload(pickCode: pickCode)
            savePlaybackCookie(mergedCookie, for: pickCode)
            Pan115DiagLog.shared.record("兜底通道 webapi 成功(\(pickCode))")
            return url
        } catch {
            let fallbackErrorText = (error as? LocalizedError)?.errorDescription ?? "\(error)"
            Pan115DiagLog.shared.record("兜底通道 webapi 也失败(\(pickCode))：\(fallbackErrorText)")
            throw SourceError.message("115 取链失败：主通道[\(primaryErrorText)]；兜底[\(fallbackErrorText)]")
        }
    }

    /// 通道 1：M115 加密请求 `https://proapi.115.com/app/chrome/downurl`
    private func resolveViaM115(pickCode: String) async throws -> (URL, String) {
        let key = Pan115Crypto.generateKey()
        let jsonData = try JSONSerialization.data(withJSONObject: ["pickcode": pickCode])
        let encoded = Pan115Crypto.encode(input: jsonData, key: key)
        let ts = Int64(Date().timeIntervalSince1970)
        let urlString = "https://proapi.115.com/app/chrome/downurl?t=\(ts)"
        let form = formEncode(["data": encoded])

        let (data, http) = try await rawRequest(
            urlString,
            method: "POST",
            formBody: form,
            includeAuthCookie: true,
            extraHeaders: ["Accept": "application/json;charset=UTF-8"]
        )
        guard http.statusCode == 200 else { throw SourceError.http(http.statusCode, urlString) }

        let obj = try parseJSON(data, context: "M115 直链接口")
        try checkAPIStatus(obj, context: "M115 取链")

        guard let encodedResp = obj["data"] as? String, !encodedResp.isEmpty else {
            throw SourceError.parse("M115 返回缺少加密 data 字段")
        }
        let plainData = try Pan115Crypto.decode(input: encodedResp, key: key)
        let decodedObj = try parseJSON(plainData, context: "解密 M115 直链载荷")

        var resolvedURLString = ""
        for (_, value) in decodedObj {
            guard let item = value as? [String: Any] else { continue }
            if let urlDict = item["url"] as? [String: Any], let u = urlDict["url"] as? String, !u.isEmpty {
                resolvedURLString = u
                break
            }
            if let u = item["url"] as? String, !u.isEmpty {
                resolvedURLString = u
                break
            }
            if let u = item["file_url"] as? String, !u.isEmpty {
                resolvedURLString = u
                break
            }
        }
        guard !resolvedURLString.isEmpty, let finalURL = URL(string: resolvedURLString) else {
            throw SourceError.parse("M115 解密成功但未包含有效下载 URL（文件可能为空或被限制）")
        }
        let merged = mergeCookies(baseCookie: Pan115Config.shared.currentCookie(), response: http)
        return (finalURL, merged)
    }

    /// 通道 2（兜底）：`https://webapi.115.com/files/download?pickcode=<pick_code>`
    private func resolveViaWebDownload(pickCode: String) async throws -> (URL, String) {
        var comps = URLComponents(string: "https://webapi.115.com/files/download")!
        comps.queryItems = [URLQueryItem(name: "pickcode", value: pickCode)]
        let urlString = comps.url!.absoluteString

        let (data, http) = try await rawRequest(urlString, includeAuthCookie: true)
        guard http.statusCode == 200 else { throw SourceError.http(http.statusCode, urlString) }

        let obj = try parseJSON(data, context: "webapi 兜底下载接口")
        try checkAPIStatus(obj, context: "兜底取链")

        let candidate = anyString(obj["file_url"]).isEmpty ? anyString(obj["url"]) : anyString(obj["file_url"])
        guard !candidate.isEmpty, let finalURL = URL(string: candidate) else {
            throw SourceError.parse("兜底接口未返回有效 file_url")
        }
        let merged = mergeCookies(baseCookie: Pan115Config.shared.currentCookie(), response: http)
        return (finalURL, merged)
    }

    // MARK: - 内部工具

    private func savePlaybackCookie(_ cookie: String, for pickCode: String) {
        headerLock.lock()
        playbackCookies[pickCode] = cookie
        headerLock.unlock()
    }

    private func ensureLoggedIn() throws {
        guard Pan115Config.shared.hasValidCookie else {
            throw SourceError.message("115网盘未登录：请到「我的 → 源管理与设置 → 115网盘 → 配置」扫码或粘贴 Cookie")
        }
    }

    private func rawRequest(
        _ urlString: String,
        method: String = "GET",
        formBody: String? = nil,
        includeAuthCookie: Bool,
        extraHeaders: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {
        guard let url = URL(string: urlString) else { throw SourceError.badURL(urlString) }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.timeoutInterval = 25
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        if includeAuthCookie {
            let cookie = Pan115Config.shared.currentCookie()
            if !cookie.isEmpty {
                req.setValue(cookie, forHTTPHeaderField: "Cookie")
            }
        }
        if let formBody {
            req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
            req.httpBody = Data(formBody.utf8)
        }
        for (k, v) in extraHeaders {
            req.setValue(v, forHTTPHeaderField: k)
        }
        let (data, resp) = try await session.data(for: req)
        guard let http = resp as? HTTPURLResponse else {
            throw SourceError.message("无 HTTP 响应")
        }
        return (data, http)
    }

    private func formEncode(_ params: [String: String]) -> String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return params.map { k, v in
            let ek = k.addingPercentEncoding(withAllowedCharacters: allowed) ?? k
            let ev = v.addingPercentEncoding(withAllowedCharacters: allowed) ?? v
            return "\(ek)=\(ev)"
        }.joined(separator: "&")
    }

    private func parseJSON(_ data: Data, context: String) throws -> [String: Any] {
        let text = stripBOM(String(data: data, encoding: .utf8) ?? "")
        guard let d = text.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else {
            throw SourceError.parse("\(context)返回不是有效 JSON")
        }
        return obj
    }

    private func isStateSuccess(_ value: Any?) -> Bool {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.intValue != 0 }
        if let s = value as? String { return s == "1" || s.lowercased() == "true" }
        return false
    }

    private func extractErrorMessage(_ obj: [String: Any]) -> String? {
        for key in ["error", "msg", "message"] {
            let s = anyString(obj[key]).trimmingCharacters(in: .whitespacesAndNewlines)
            if !s.isEmpty { return s }
        }
        return nil
    }

    private func checkAPIStatus(_ obj: [String: Any], context: String) throws {
        if obj["state"] != nil, isStateSuccess(obj["state"]) { return }
        let errNo = Int(anyString(obj["errNo"])) ?? Int(anyString(obj["errno"])) ?? 0
        if obj["state"] == nil && errNo == 0 { return }
        let msg = extractErrorMessage(obj) ?? "接口返回异常"
        if errNo == 99 || errNo == 990001 || msg.contains("登录") {
            throw SourceError.message("115 登录凭证已失效（\(errNo)）：请重新扫码或更新 Cookie")
        }
        throw SourceError.message("\(context)失败（\(errNo)）：\(msg)")
    }

    private func parseItem(_ dict: [String: Any]) -> Pan115Item? {
        let name = anyString(dict["n"])
        guard !name.isEmpty else { return nil }
        let fid = anyString(dict["fid"])
        let cid = anyString(dict["cid"])
        let pid = anyString(dict["pid"])
        let pc = anyString(dict["pc"])
        let ext = anyString(dict["ico"])
        let size = Int64(anyString(dict["s"])) ?? 0
        let thumb = anyString(dict["u"])
        return Pan115Item(fid: fid, cid: cid, pid: pid, name: name, pickCode: pc, ext: ext, size: size, thumbURL: thumb)
    }

    private func mergeCookies(baseCookie: String, response: HTTPURLResponse) -> String {
        guard let respURL = response.url else { return baseCookie }
        var strHeaders: [String: String] = [:]
        for (k, v) in response.allHeaderFields {
            if let ks = k as? String, let vs = v as? String {
                strHeaders[ks] = vs
            }
        }
        let extra = HTTPCookie.cookies(withResponseHeaderFields: strHeaders, for: respURL)
        guard !extra.isEmpty else { return baseCookie }
        var merged = Pan115Config.parseCookiePairs(baseCookie)
        for c in extra where !c.name.isEmpty && !c.value.isEmpty {
            merged[c.name] = c.value
        }
        return Pan115Config.buildCookieString(from: merged)
    }
}

// MARK: - 115网盘原生书源

final class Pan115Source: BookSource {
    static let sourceId = "11500000000000000000000000000115"
    let id = Pan115Source.sourceId
    let name = "115网盘"
    let host = "https://115.com"
    let desc = "直连个人 115 网盘有声书（在 设置 → 源管理 → 115网盘 → 配置 里扫码或粘贴 Cookie）。"
    var streamsWithHeaders: Bool { true }

    private let api = Pan115API.shared

    func menus() async throws -> [CategoryMenu] {
        let rootCid = Pan115Config.shared.currentRootCid()
        let items = try await api.listAll(cid: rootCid)
        let folders = items
            .filter { $0.isDirectory && !$0.cid.isEmpty }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        var cats: [SourceCategory] = [
            SourceCategory(title: "全部 / 根目录", url: "pan115://cat/\(rootCid)")
        ]
        cats.append(contentsOf: folders.map {
            SourceCategory(title: $0.name, url: "pan115://cat/\($0.cid)")
        })
        return [CategoryMenu(title: "115目录", categories: cats)]
    }

    func books(in category: SourceCategory, page: Int) async throws -> [Book] {
        guard page >= 1 else { return [] }
        let catCid = extractCid(from: category.url, prefix: "pan115://cat/")
            ?? Pan115Config.shared.currentRootCid()
        let items = try await api.listAll(cid: catCid)

        let folders = items
            .filter { $0.isDirectory && !$0.cid.isEmpty }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        let audioFiles = items.filter { $0.isAudio && !$0.pickCode.isEmpty }
        let cover = items.first(where: { $0.isCoverImage })?.thumbURL ?? ""

        var allBooks: [Book] = []
        if !audioFiles.isEmpty {
            let rootCid = Pan115Config.shared.currentRootCid()
            let title = (catCid == rootCid) ? "根目录音频" : category.title
            allBooks.append(Book(
                sourceId: id,
                title: title,
                author: "",
                artist: "115网盘",
                cover: cover,
                bookURL: "pan115://book/\(catCid)",
                intro: "目录内含 \(audioFiles.count) 个音频文件"
            ))
        }

        for folder in folders {
            let cachedCover = api.cachedItems(for: folder.cid)?.first(where: { $0.isCoverImage })?.thumbURL ?? ""
            allBooks.append(Book(
                sourceId: id,
                title: folder.name,
                author: "",
                artist: "115网盘",
                cover: cachedCover,
                bookURL: "pan115://book/\(folder.cid)",
                intro: ""
            ))
        }

        // 每页 60 本切片返回，避免超大文件夹一次性塞入几百本书导致分类网格页卡顿
        let perPage = 60
        let start = (page - 1) * perPage
        guard start < allBooks.count else { return [] }
        let end = min(start + perPage, allBooks.count)
        return Array(allBooks[start..<end])
    }

    func search(keyword: String, page: Int) async throws -> [Book] {
        guard page <= 1 else { return [] }
        let rootCid = Pan115Config.shared.currentRootCid()
        let items = try await api.search(keyword: keyword, cid: rootCid, page: page, limit: 50)

        var seen = Set<String>()
        var out: [Book] = []

        for item in items {
            if item.isDirectory, !item.cid.isEmpty {
                let url = "pan115://book/\(item.cid)"
                guard !seen.contains(url) else { continue }
                seen.insert(url)
                out.append(Book(
                    sourceId: id,
                    title: item.name,
                    author: "",
                    artist: "115网盘目录",
                    cover: "",
                    bookURL: url,
                    intro: ""
                ))
            } else if item.isAudio, !item.pickCode.isEmpty {
                let url = "pan115://single/\(item.pickCode)"
                guard !seen.contains(url) else { continue }
                seen.insert(url)
                out.append(Book(
                    sourceId: id,
                    title: item.name,
                    author: "",
                    artist: "115网盘音频",
                    cover: item.thumbURL,
                    bookURL: url,
                    intro: ""
                ))
            }
        }
        return out.sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    func detail(for book: Book) async throws -> BookDetail {
        if let pickCode = extractCid(from: book.bookURL, prefix: "pan115://single/") {
            return BookDetail(
                episodes: [Episode(title: book.title, url: "pan115://\(pickCode)")],
                intro: "115网盘单集音频",
                artist: book.artist,
                author: book.author,
                cover: book.cover
            )
        }

        guard let cid = extractCid(from: book.bookURL, prefix: "pan115://book/") else {
            throw SourceError.parse("无效的 115 书籍标识")
        }

        let items = try await api.listAll(cid: cid)
        let cover = items.first(where: { $0.isCoverImage })?.thumbURL ?? book.cover

        let audioFiles = items
            .filter { $0.isAudio && !$0.pickCode.isEmpty }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }

        var episodes: [Episode] = audioFiles.map { item in
            Episode(title: stripAudioExtension(item.name), url: "pan115://\(item.pickCode)")
        }

        // 若当前目录只有分卷子目录（如 第一部/第二部），展开一级子目录并按自然序拼接章节（限制数量与耗时，避免卡死或超时）
        if episodes.isEmpty {
            let subFolders = items
                .filter { $0.isDirectory && !$0.cid.isEmpty }
                .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            let startedAt = Date()
            for (idx, sub) in subFolders.prefix(8).enumerated() {
                try Task.checkCancellation()
                if Date().timeIntervalSince(startedAt) > 12 { break }
                if idx > 0 || !items.isEmpty {
                    try await Task.sleep(nanoseconds: 380_000_000)
                }
                let subItems = try await api.listAll(cid: sub.cid)
                let subAudio = subItems
                    .filter { $0.isAudio && !$0.pickCode.isEmpty }
                    .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
                for f in subAudio {
                    let title = subFolders.count > 1 ? "\(sub.name) / \(stripAudioExtension(f.name))" : stripAudioExtension(f.name)
                    episodes.append(Episode(title: title, url: "pan115://\(f.pickCode)"))
                }
            }
        }

        guard !episodes.isEmpty else {
            throw SourceError.parse("该文件夹内没有音频文件（支持 mp3/m4a/flac/wav/ogg/aac/opus）")
        }

        return BookDetail(
            episodes: episodes,
            intro: "115网盘有声书（共 \(episodes.count) 集，点击播放时实时解析直链）",
            artist: "115网盘",
            author: "",
            cover: cover
        )
    }

    func audioURL(for episode: Episode) async throws -> URL {
        guard let pickCode = extractCid(from: episode.url, prefix: "pan115://") else {
            throw SourceError.badURL(episode.url)
        }
        return try await api.resolveDownloadURL(pickCode: pickCode)
    }

    func audioHeaders(for episode: Episode) -> [String: String] {
        let pickCode = extractCid(from: episode.url, prefix: "pan115://") ?? ""
        let cookie = pickCode.isEmpty ? Pan115Config.shared.currentCookie() : api.cookieHeaderForPlayback(pickCode: pickCode)
        var headers = ["User-Agent": Pan115API.userAgent]
        if !cookie.isEmpty {
            headers["Cookie"] = cookie
        }
        return headers
    }

    func testConnection() async throws -> String {
        let rootCid = Pan115Config.shared.currentRootCid()
        let (items, total) = try await api.listPage(cid: rootCid, offset: 0, limit: 20)
        let folders = items.filter(\.isDirectory).count
        let audios = items.filter(\.isAudio).count
        return "连接有效（根目录 cid=\(rootCid)，共 \(total) 项；当前页含 \(folders) 个文件夹、\(audios) 个音频）"
    }

    private func extractCid(from url: String, prefix: String) -> String? {
        guard url.hasPrefix(prefix) else { return nil }
        let rest = String(url.dropFirst(prefix.count))
        return rest.isEmpty ? nil : rest
    }

    private func stripAudioExtension(_ filename: String) -> String {
        guard let dot = filename.lastIndex(of: ".") else { return filename }
        let ext = filename[filename.index(after: dot)...]
        guard !ext.isEmpty, Pan115Item.audioExtensions.contains(ext.lowercased()) else { return filename }
        return String(filename[..<dot])
    }
}
