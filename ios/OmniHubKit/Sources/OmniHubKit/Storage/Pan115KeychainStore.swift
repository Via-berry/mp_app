import Foundation
import Security

/// 115 Cookie 安全存储错误。
public enum Pan115KeychainError: Error, Sendable, Equatable {
  case osStatus(Int32)
}

/// 115 Cookie 独立 Keychain 持久化抽象，测试必须使用内存假实现，禁止触碰真实系统 Keychain。
public protocol Pan115CredentialStoring: Sendable {
  /// 读取当前保存的原始 115 Cookie 字符串。
  func readCookie() -> String?
  /// 写入真实 115 Cookie 字符串。
  func writeCookie(_ cookie: String) throws
  /// 清除已保存的 115 Cookie。
  @discardableResult
  func deleteCookie() -> Bool
}

/// 内存态 115 Cookie 存储实现（供离线单元测试与预览使用）。
public final class InMemoryPan115KeychainStore: Pan115CredentialStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var cookie: String?

  public init(initialCookie: String? = nil) {
    self.cookie = initialCookie
  }

  public func readCookie() -> String? {
    lock.lock()
    defer { lock.unlock() }
    return cookie
  }

  public func writeCookie(_ cookie: String) throws {
    lock.lock()
    self.cookie = cookie
    lock.unlock()
  }

  @discardableResult
  public func deleteCookie() -> Bool {
    lock.lock()
    cookie = nil
    lock.unlock()
    return true
  }
}

/// 基于独立 Keychain service 的系统级 115 Cookie 存储，完全隔离于 MoviePilot 主会话 TokenStore。
public final class SystemPan115KeychainStore: Pan115CredentialStoring, Sendable {
  private let service: String
  private let account: String

  public init(
    service: String = "com.moviepilot.omnihub.pan115.cookie.v1",
    account: String = "default"
  ) {
    self.service = service
    self.account = account
  }

  public func readCookie() -> String? {
    var query = baseQuery()
    query[kSecReturnData as String] = true
    query[kSecMatchLimit as String] = kSecMatchLimitOne
    var result: CFTypeRef?
    let status = SecItemCopyMatching(query as CFDictionary, &result)
    guard status == errSecSuccess, let data = result as? Data else {
      return nil
    }
    return String(data: data, encoding: .utf8)
  }

  public func writeCookie(_ cookie: String) throws {
    let query = baseQuery()
    let attributes: [String: Any] = [kSecValueData as String: Data(cookie.utf8)]
    let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
    if updateStatus == errSecSuccess {
      return
    }
    guard updateStatus == errSecItemNotFound else {
      throw Pan115KeychainError.osStatus(updateStatus)
    }
    var item = query.merging(attributes) { _, new in new }
    item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    let addStatus = SecItemAdd(item as CFDictionary, nil)
    guard addStatus == errSecSuccess else {
      throw Pan115KeychainError.osStatus(addStatus)
    }
  }

  @discardableResult
  public func deleteCookie() -> Bool {
    let status = SecItemDelete(baseQuery() as CFDictionary)
    return status == errSecSuccess || status == errSecItemNotFound
  }

  private func baseQuery() -> [String: Any] {
    [
      kSecClass as String: kSecClassGenericPassword,
      kSecAttrService as String: service,
      kSecAttrAccount as String: account,
      kSecAttrSynchronizable as String: false,
    ]
  }
}

/// 115 Cookie 读写、脱敏与防覆盖门面。
public final class Pan115KeychainStore: Sendable {
  private let backend: any Pan115CredentialStoring

  public init(backend: any Pan115CredentialStoring = SystemPan115KeychainStore()) {
    self.backend = backend
  }

  /// 读取真实 Cookie（可能为空）。
  public func readCookie() -> String? {
    guard let value = backend.readCookie()?.trimmingCharacters(in: .whitespacesAndNewlines),
      !value.isEmpty
    else { return nil }
    return value
  }

  /// 返回供设置输入框展示的脱敏 Cookie；无 Cookie 时返回空串。
  public func readMaskedCookieForDisplay() -> String {
    guard let real = readCookie() else { return "" }
    return Self.maskCookie(real)
  }

  /// 返回脱敏状态摘要，如 `UID: 123***`。
  public func maskedUIDSummary() -> String {
    Self.maskedUIDSummary(from: readCookie())
  }

  /// 直接写入真实 Cookie（扫码登录或程序内部校验后使用）；拒绝写入脱敏字符串。
  @discardableResult
  public func saveVerifiedCookie(_ cookie: String) throws -> Bool {
    let trimmed = cookie.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty, !Self.isMaskedCookie(trimmed) else {
      return false
    }
    try backend.writeCookie(trimmed)
    return true
  }

  /// 处理来自设置页输入框的 Cookie 保存：若为脱敏文本则视作未修改，严禁覆盖真实 Cookie；返回是否实际更新了存储。
  @discardableResult
  public func saveFromEditor(_ input: String) throws -> Bool {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    if trimmed.isEmpty {
      backend.deleteCookie()
      return true
    }
    if Self.isMaskedCookie(trimmed) {
      return false
    }
    try backend.writeCookie(trimmed)
    return true
  }

  /// 清除已持久化的 115 Cookie。
  @discardableResult
  public func clearCookie() -> Bool {
    backend.deleteCookie()
  }

  /// 脱敏规则：保留 `key=`，每个值仅露出前 2 位并拼接 `***`。
  public static func maskCookie(_ rawCookie: String) -> String {
    let pairs = parseCookiePairs(rawCookie)
    guard !pairs.isEmpty else {
      let trimmed = rawCookie.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { return "" }
      return "\(String(trimmed.prefix(2)))***"
    }
    return pairs.map { key, value in
      let prefix = String(value.prefix(2))
      return "\(key)=\(prefix)***"
    }.joined(separator: "; ")
  }

  /// 判定文本是否为脱敏串（包含 `***` 占位符），防止误覆盖真实 Cookie。
  public static func isMaskedCookie(_ input: String) -> Bool {
    let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return false }
    let pairs = parseCookiePairs(trimmed)
    if pairs.isEmpty {
      return trimmed.contains("***")
    }
    return pairs.contains { _, value in
      value.hasSuffix("***") || value.contains("***")
    }
  }

  /// 从 Cookie 提取 `UID` 并生成 `UID: xxx***` 脱敏摘要。
  public static func maskedUIDSummary(from cookie: String?) -> String {
    guard let cookie = cookie?.trimmingCharacters(in: .whitespacesAndNewlines), !cookie.isEmpty
    else {
      return "未登录"
    }
    let pairs = parseCookiePairs(cookie)
    if let uid = pairs.first(where: { $0.0.uppercased() == "UID" })?.1, !uid.isEmpty {
      let prefix = String(uid.prefix(3))
      return "UID: \(prefix)***"
    }
    return "Cookie 已配置 (***)"
  }

  /// 解析分号分隔的 Cookie 键值对（保留顺序）。
  public static func parseCookiePairs(_ rawCookie: String) -> [(String, String)] {
    rawCookie
      .split(separator: ";")
      .compactMap { segment in
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let eqIndex = trimmed.firstIndex(of: "=") else { return nil }
        let key = String(trimmed[..<eqIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        let value = String(trimmed[trimmed.index(after: eqIndex)...])
          .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return nil }
        return (key, value)
      }
  }
}
