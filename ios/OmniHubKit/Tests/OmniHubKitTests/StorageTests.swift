import Foundation
import Testing

@testable import OmniHubKit

/// 验证存储层：内存 Keychain 隔离与 Cookie 脱敏防覆盖、Host 自动迁移与安全提醒、UnlockCache 24h TTL。
struct StorageTests {
  @Test func cookieMaskingPreservesKeysAndNeverOverwritesRealCookie() throws {
    let backend = InMemoryPan115KeychainStore()
    let store = Pan115KeychainStore(backend: backend)

    let realCookie = "UID=123456_A1_abcdef; CID=987654321; SEID=xy0987654321"
    #expect(try store.saveVerifiedCookie(realCookie))
    #expect(store.readCookie() == realCookie)

    let masked = store.readMaskedCookieForDisplay()
    #expect(masked == "UID=12***; CID=98***; SEID=xy***")
    #expect(Pan115KeychainStore.isMaskedCookie(masked))
    #expect(store.maskedUIDSummary() == "UID: 123***")

    // 编辑框原样回填脱敏串提交时严禁覆盖真实 Cookie
    let savedMasked = try store.saveFromEditor(masked)
    #expect(!savedMasked)
    #expect(store.readCookie() == realCookie)

    // 直接调用 saveVerifiedCookie 也不允许写入脱敏串
    #expect(try !store.saveVerifiedCookie(masked))
    #expect(store.readCookie() == realCookie)

    // 传入新真实 Cookie 正常更新
    let newCookie = "UID=998877; CID=112233; SEID=zz4455"
    #expect(try store.saveFromEditor(newCookie))
    #expect(store.readCookie() == newCookie)
    #expect(store.maskedUIDSummary() == "UID: 998***")

    // 传入空串清除
    #expect(try store.saveFromEditor("   "))
    #expect(store.readCookie() == nil)
    #expect(store.maskedUIDSummary() == "未登录")
  }

  @Test func settingsStoreMigratesLegacyLANHostsAndFlagsInsecurePublicHTTP() {
    let kv = InMemoryOmniHubKeyValueStore()
    kv.set(OmniHubSettingsStore.legacyDian115Host, forKey: "omnihub.dian115_host")
    kv.set(OmniHubSettingsStore.legacyPansouHost, forKey: "omnihub.pansou_host")

    let settings = OmniHubSettingsStore(storage: kv)
    #expect(settings.dian115Host == OmniHubSettingsStore.defaultDian115Host)
    #expect(settings.pansouHost == OmniHubSettingsStore.defaultPansouHost)
    #expect(settings.movieCid == Pan115Defaults.movieCid)
    #expect(settings.tvCid == Pan115Defaults.tvCid)
    #expect(settings.deviceType == .web)

    settings.dian115Host = "https://custom.example.com/dian115/"
    #expect(settings.dian115Host == "https://custom.example.com/dian115")

    // 公网 HTTP 安全提醒判定
    #expect(OmniHubSettingsStore.isInsecurePublicHTTP("http://example.com/dian115"))
    #expect(OmniHubSettingsStore.isInsecurePublicHTTP("http://172.32.0.1:8080"))
    #expect(OmniHubSettingsStore.isInsecurePublicHTTP("http://172.16.attacker.com/dian115"))
    #expect(!OmniHubSettingsStore.isInsecurePublicHTTP("https://mp.215736296.xyz/dian115"))
    #expect(!OmniHubSettingsStore.isInsecurePublicHTTP("http://192.168.50.81:8924"))
    #expect(!OmniHubSettingsStore.isInsecurePublicHTTP("http://10.0.0.2:8924"))
    #expect(!OmniHubSettingsStore.isInsecurePublicHTTP("http://172.16.1.2:8924"))
    #expect(!OmniHubSettingsStore.isInsecurePublicHTTP("http://172.31.255.2:8924"))
    #expect(!OmniHubSettingsStore.isInsecurePublicHTTP("http://localhost:8924"))
    #expect(!OmniHubSettingsStore.isInsecurePublicHTTP("http://127.0.0.1:8924"))
  }

  @Test func unlockCacheEnforces24HourTTLWithInjectedClock() {
    let clock = TestClock()
    let cache = UnlockCache(
      storage: InMemoryOmniHubKeyValueStore(),
      ttl: UnlockCache.defaultTTL,
      now: { clock.now() }
    )

    let item = Dian115UnlockResult(
      code: "ok",
      shareUrl: "https://115.com/s/sw123?password=abcd",
      shareCode: "sw123",
      receiveCode: "abcd"
    )
    cache.set(item, for: "share-1")

    // 无有效链接的结果不写入缓存
    let emptyItem = Dian115UnlockResult(code: "ok")
    cache.set(emptyItem, for: "share-empty")
    #expect(cache.get(shareId: "share-empty") == nil)

    // 23 小时 59 分 59 秒内依然命中
    clock.advance(by: 24 * 60 * 60 - 1)
    #expect(cache.get(shareId: "share-1") == item)

    // 写入第二条，随后再推进 1 秒使 share-1 达到 24 小时
    cache.set(item, for: "share-2")
    clock.advance(by: 1)
    #expect(cache.get(shareId: "share-1") == nil)
    #expect(cache.get(shareId: "share-2") == item)

    // 再次推进 24 小时并验证 purgeExpired 清理计数
    clock.advance(by: 24 * 60 * 60)
    #expect(cache.purgeExpired() == 1)
    #expect(cache.get(shareId: "share-2") == nil)
  }
}
