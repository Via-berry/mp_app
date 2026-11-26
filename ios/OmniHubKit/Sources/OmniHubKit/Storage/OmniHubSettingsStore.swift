import Foundation

/// OmniHub 本地键值持久化抽象（用于设置项与解锁缓存）。
public protocol OmniHubKeyValueStoring: Sendable {
  func string(forKey key: String) -> String?
  func set(_ value: String?, forKey key: String)
  func data(forKey key: String) -> Data?
  func set(_ value: Data?, forKey key: String)
  func removeObject(forKey key: String)
}

/// 内存态键值存储实现（供离线单测与预览使用）。
public final class InMemoryOmniHubKeyValueStore: OmniHubKeyValueStoring, @unchecked Sendable {
  private let lock = NSLock()
  private var strings: [String: String] = [:]
  private var datas: [String: Data] = [:]

  public init() {}

  public func string(forKey key: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return strings[key]
  }

  public func set(_ value: String?, forKey key: String) {
    lock.lock()
    strings[key] = value
    lock.unlock()
  }

  public func data(forKey key: String) -> Data? {
    lock.lock()
    defer { lock.unlock() }
    return datas[key]
  }

  public func set(_ value: Data?, forKey key: String) {
    lock.lock()
    datas[key] = value
    lock.unlock()
  }

  public func removeObject(forKey key: String) {
    lock.lock()
    strings.removeValue(forKey: key)
    datas.removeValue(forKey: key)
    lock.unlock()
  }
}

/// 基于 `UserDefaults` 的本地键值存储实现。
public final class UserDefaultsOmniHubKeyValueStore: OmniHubKeyValueStoring, @unchecked Sendable {
  private let defaults: UserDefaults
  private let lock = NSLock()

  public init(suiteName: String? = "com.moviepilot.omnihub.settings.v1") {
    if let suiteName, let suite = UserDefaults(suiteName: suiteName) {
      self.defaults = suite
    } else {
      self.defaults = .standard
    }
  }

  public func string(forKey key: String) -> String? {
    lock.lock()
    defer { lock.unlock() }
    return defaults.string(forKey: key)
  }

  public func set(_ value: String?, forKey key: String) {
    lock.lock()
    if let value {
      defaults.set(value, forKey: key)
    } else {
      defaults.removeObject(forKey: key)
    }
    lock.unlock()
  }

  public func data(forKey key: String) -> Data? {
    lock.lock()
    defer { lock.unlock() }
    return defaults.data(forKey: key)
  }

  public func set(_ value: Data?, forKey key: String) {
    lock.lock()
    if let value {
      defaults.set(value, forKey: key)
    } else {
      defaults.removeObject(forKey: key)
    }
    lock.unlock()
  }

  public func removeObject(forKey key: String) {
    lock.lock()
    defaults.removeObject(forKey: key)
    lock.unlock()
  }
}

/// OmniHub 本地设置持久化存储（无远程配置开关，支持历史内网 Host 自动迁移与明文提醒判定）。
public final class OmniHubSettingsStore: Sendable {
  public static let defaultDian115Host = "https://mp.215736296.xyz/dian115"
  public static let legacyDian115Host = "http://192.168.50.81:8924"

  public static let defaultPansouHost = "https://mp.215736296.xyz/pansou"
  public static let legacyPansouHost = "http://192.168.50.81:8888"

  private enum Keys {
    static let dian115Host = "omnihub.dian115_host"
    static let pansouHost = "omnihub.pansou_host"
    static let pansouBearerToken = "omnihub.pansou_bearer_token"
    static let movieCid = "omnihub.pan115_movie_cid"
    static let tvCid = "omnihub.pan115_tv_cid"
    static let deviceType = "omnihub.pan115_device_type"
  }

  private let storage: any OmniHubKeyValueStoring
  private let lock = NSLock()

  public init(storage: any OmniHubKeyValueStoring = UserDefaultsOmniHubKeyValueStore()) {
    self.storage = storage
    migrateLegacyHostsIfNeeded()
  }

  /// 当前生效的癫影网关 Host（自动迁移历史内网默认值并去除尾斜杠）。
  public var dian115Host: String {
    get {
      lock.lock()
      defer { lock.unlock() }
      let raw = storage.string(forKey: Keys.dian115Host)
      return Self.normalizeDian115Host(raw)
    }
    set {
      lock.lock()
      let normalized = Self.normalizeDian115Host(newValue)
      storage.set(normalized, forKey: Keys.dian115Host)
      lock.unlock()
    }
  }

  /// 当前生效的 PanSou 网关 Host（自动迁移历史内网默认值并去除尾斜杠）。
  public var pansouHost: String {
    get {
      lock.lock()
      defer { lock.unlock() }
      let raw = storage.string(forKey: Keys.pansouHost)
      return Self.normalizePansouHost(raw)
    }
    set {
      lock.lock()
      let normalized = Self.normalizePansouHost(newValue)
      storage.set(normalized, forKey: Keys.pansouHost)
      lock.unlock()
    }
  }

  /// PanSou 可选 Bearer Token。
  public var pansouBearerToken: String {
    get {
      lock.lock()
      defer { lock.unlock() }
      return storage.string(forKey: Keys.pansouBearerToken)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
    set {
      lock.lock()
      let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
      storage.set(trimmed.isEmpty ? nil : trimmed, forKey: Keys.pansouBearerToken)
      lock.unlock()
    }
  }

  /// 115 默认电影目录 CID。
  public var movieCid: String {
    get {
      lock.lock()
      defer { lock.unlock() }
      let value = storage.string(forKey: Keys.movieCid)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return (value?.isEmpty == false) ? value! : Pan115Defaults.movieCid
    }
    set {
      lock.lock()
      let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
      storage.set(trimmed.isEmpty ? Pan115Defaults.movieCid : trimmed, forKey: Keys.movieCid)
      lock.unlock()
    }
  }

  /// 115 默认剧集目录 CID。
  public var tvCid: String {
    get {
      lock.lock()
      defer { lock.unlock() }
      let value = storage.string(forKey: Keys.tvCid)?
        .trimmingCharacters(in: .whitespacesAndNewlines)
      return (value?.isEmpty == false) ? value! : Pan115Defaults.tvCid
    }
    set {
      lock.lock()
      let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
      storage.set(trimmed.isEmpty ? Pan115Defaults.tvCid : trimmed, forKey: Keys.tvCid)
      lock.unlock()
    }
  }

  /// 115 扫码登录设备身份类型（默认 `.web`）。
  public var deviceType: Pan115DeviceType {
    get {
      lock.lock()
      defer { lock.unlock() }
      if let raw = storage.string(forKey: Keys.deviceType),
        let parsed = Pan115DeviceType(rawValue: raw)
      {
        return parsed
      }
      return .web
    }
    set {
      lock.lock()
      storage.set(newValue.rawValue, forKey: Keys.deviceType)
      lock.unlock()
    }
  }

  /// 判断 Host 是否为公网明文 `http://`（非 `192.168./10./172.16-31./localhost/127.0.0.1`），用于设置页安全提醒。
  public static func isInsecurePublicHTTP(_ host: String) -> Bool {
    let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let url = URL(string: trimmed),
      url.scheme?.lowercased() == "http",
      let hostName = url.host?.lowercased(), !hostName.isEmpty
    else {
      return false
    }
    return !isPrivateOrLocalHost(hostName)
  }

  private func migrateLegacyHostsIfNeeded() {
    lock.lock()
    defer { lock.unlock() }
    if let storedDian = storage.string(forKey: Keys.dian115Host) {
      let normalized = Self.normalizeDian115Host(storedDian)
      if normalized != storedDian {
        storage.set(normalized, forKey: Keys.dian115Host)
      }
    }
    if let storedPansou = storage.string(forKey: Keys.pansouHost) {
      let normalized = Self.normalizePansouHost(storedPansou)
      if normalized != storedPansou {
        storage.set(normalized, forKey: Keys.pansouHost)
      }
    }
  }

  private static func normalizeDian115Host(_ raw: String?) -> String {
    let trimmed = stripTrailingSlash(raw)
    if trimmed.isEmpty || trimmed.lowercased() == legacyDian115Host {
      return defaultDian115Host
    }
    return trimmed
  }

  private static func normalizePansouHost(_ raw: String?) -> String {
    let trimmed = stripTrailingSlash(raw)
    if trimmed.isEmpty || trimmed.lowercased() == legacyPansouHost {
      return defaultPansouHost
    }
    return trimmed
  }

  private static func stripTrailingSlash(_ raw: String?) -> String {
    var trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    while trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    return trimmed
  }

  private static func isPrivateOrLocalHost(_ host: String) -> Bool {
    if host == "localhost" || host == "127.0.0.1" || host == "::1" {
      return true
    }
    let octets = host.split(separator: ".", omittingEmptySubsequences: false).compactMap {
      Int($0)
    }
    guard octets.count == 4, octets.allSatisfy({ (0...255).contains($0) }) else {
      return false
    }
    if octets[0] == 10 {
      return true
    }
    if octets[0] == 192 && octets[1] == 168 {
      return true
    }
    if octets[0] == 172 && (16...31).contains(octets[1]) {
      return true
    }
    return false
  }
}
