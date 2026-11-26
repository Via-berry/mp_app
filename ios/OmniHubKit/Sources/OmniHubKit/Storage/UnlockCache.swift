import Foundation

/// 癫影资源解锁凭据 24 小时 TTL 本地缓存。
public final class UnlockCache: Sendable {
  /// 默认缓存有效期：24 小时（86400 秒）。
  public static let defaultTTL: TimeInterval = 24 * 60 * 60

  private struct Entry: Codable, Sendable {
    let result: Dian115UnlockResult
    let cachedAtEpochSeconds: TimeInterval
  }

  private let storageKey = "omnihub.dian115_unlock_cache.v1"
  private let storage: any OmniHubKeyValueStoring
  private let ttl: TimeInterval
  private let now: @Sendable () -> Date
  private let lock = NSLock()

  public init(
    storage: any OmniHubKeyValueStoring = InMemoryOmniHubKeyValueStore(),
    ttl: TimeInterval = UnlockCache.defaultTTL,
    now: @escaping @Sendable () -> Date = { Date() }
  ) {
    self.storage = storage
    self.ttl = ttl
    self.now = now
  }

  /// 读取未过期的解锁结果；若已满或超过 TTL 则自动淘汰并返回 `nil`。
  public func get(shareId: String) -> Dian115UnlockResult? {
    let key = shareId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty else { return nil }

    lock.lock()
    defer { lock.unlock() }
    var entries = loadEntries()
    guard let entry = entries[key] else { return nil }

    let age = now().timeIntervalSince1970 - entry.cachedAtEpochSeconds
    if age < 0 || age >= ttl {
      entries.removeValue(forKey: key)
      saveEntries(entries)
      return nil
    }
    return entry.result
  }

  /// 写入或刷新解锁凭据（仅缓存包含有效链接的结果）。
  public func set(_ result: Dian115UnlockResult, for shareId: String) {
    let key = shareId.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !key.isEmpty, result.hasValidLink else { return }

    lock.lock()
    defer { lock.unlock() }
    var entries = loadEntries()
    entries[key] = Entry(result: result, cachedAtEpochSeconds: now().timeIntervalSince1970)
    saveEntries(entries)
  }

  /// 清理全部已过期的缓存项并返回清理条数。
  @discardableResult
  public func purgeExpired() -> Int {
    lock.lock()
    defer { lock.unlock() }
    var entries = loadEntries()
    let current = now().timeIntervalSince1970
    let before = entries.count
    entries = entries.filter { _, entry in
      let age = current - entry.cachedAtEpochSeconds
      return age >= 0 && age < ttl
    }
    let removed = before - entries.count
    if removed > 0 {
      saveEntries(entries)
    }
    return removed
  }

  /// 清空全部解锁缓存。
  public func clearAll() {
    lock.lock()
    storage.removeObject(forKey: storageKey)
    lock.unlock()
  }

  private func loadEntries() -> [String: Entry] {
    guard let data = storage.data(forKey: storageKey),
      let decoded = try? JSONDecoder().decode([String: Entry].self, from: data)
    else {
      return [:]
    }
    return decoded
  }

  private func saveEntries(_ entries: [String: Entry]) {
    if entries.isEmpty {
      storage.removeObject(forKey: storageKey)
      return
    }
    if let data = try? JSONEncoder().encode(entries) {
      storage.set(data, forKey: storageKey)
    }
  }
}
