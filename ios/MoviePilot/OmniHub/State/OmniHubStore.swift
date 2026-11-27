import Combine
import Foundation
import OmniHubKit

/// OmniHub 全局状态总线：复用 `OmniHubKit` 服务与存储，严格隔离于 MoviePilot 主会话 `TokenStore` 与主 Cookie。
@MainActor
final class OmniHubStore: ObservableObject {
  static let shared = OmniHubStore()

  let settingsStore: OmniHubSettingsStore
  let keychainStore: Pan115KeychainStore
  let unlockCache: UnlockCache
  let dian115Client: Dian115Client
  let pansouClient: PansouClient
  let pan115Client: Pan115Client
  let qrLoginClient: One115QrLoginClient

  // MARK: - 本地配置镜像（仅本地持久化，无远程配置源）

  @Published var dian115Host: String
  @Published var pansouHost: String
  @Published var pansouBearerToken: String
  @Published var movieCid: String
  @Published var tvCid: String
  @Published var deviceType: Pan115DeviceType

  // MARK: - 115 凭证状态

  @Published private(set) var pan115Status: Pan115CredentialStatus = .unknown
  @Published private(set) var pan115UidSummary: String
  @Published private(set) var pan115HasCookie: Bool
  @Published private(set) var pan115MaskedCookie: String
  @Published private(set) var isCheckingPan115Status = false
  @Published private(set) var pan115StatusError: String?

  // MARK: - 癫影账号与积分状态

  @Published private(set) var dian115Status: Dian115StatusResponse = .offlineFallback
  @Published private(set) var isRefreshingDian115Status = false
  @Published private(set) var dian115StatusError: String?
  @Published private(set) var isSigningInDian115 = false
  @Published var dian115SigninNotice: String?

  // MARK: - 24h 解锁缓存变化计数（驱动视图即时刷新）

  @Published private(set) var unlockCacheRevision: Int = 0

  init(
    settingsStore: OmniHubSettingsStore = OmniHubSettingsStore(),
    keychainStore: Pan115KeychainStore = Pan115KeychainStore(),
    unlockCache: UnlockCache = UnlockCache(
      storage: UserDefaultsOmniHubKeyValueStore(suiteName: "com.moviepilot.omnihub.unlockcache.v1")
    ),
    configuration: URLSessionConfiguration? = nil
  ) {
    self.settingsStore = settingsStore
    self.keychainStore = keychainStore
    self.unlockCache = unlockCache

    let dianClient = Dian115Client(
      settings: settingsStore,
      unlockCache: unlockCache,
      configuration: configuration
    )
    self.dian115Client = dianClient
    self.pansouClient = PansouClient(settings: settingsStore, configuration: configuration)
    self.pan115Client = Pan115Client(
      keychainStore: keychainStore,
      settingsStore: settingsStore,
      dian115Client: dianClient,
      configuration: configuration
    )
    self.qrLoginClient = One115QrLoginClient(configuration: configuration)

    self.dian115Host = settingsStore.dian115Host
    self.pansouHost = settingsStore.pansouHost
    self.pansouBearerToken = settingsStore.pansouBearerToken
    self.movieCid = settingsStore.movieCid
    self.tvCid = settingsStore.tvCid
    self.deviceType = settingsStore.deviceType

    let cookie = keychainStore.readCookie()
    self.pan115HasCookie = (cookie?.isEmpty == false)
    self.pan115UidSummary = keychainStore.maskedUIDSummary()
    self.pan115MaskedCookie = keychainStore.readMaskedCookieForDisplay()
    self.pan115Status = (cookie?.isEmpty == false) ? .unknown : .offline
  }

  // MARK: - 设置管理

  /// 当前配置的 Host 中是否存在公网明文 `http://`（需提醒安全风险）。
  var hasInsecurePublicHTTPWarning: Bool {
    OmniHubSettingsStore.isInsecurePublicHTTP(dian115Host)
      || OmniHubSettingsStore.isInsecurePublicHTTP(pansouHost)
  }

  /// 重新从本地存储同步设置值。
  func reloadSettingsFromStore() {
    dian115Host = settingsStore.dian115Host
    pansouHost = settingsStore.pansouHost
    pansouBearerToken = settingsStore.pansouBearerToken
    movieCid = settingsStore.movieCid
    tvCid = settingsStore.tvCid
    deviceType = settingsStore.deviceType
  }

  /// 保存并持久化本地 Host、Token 与 115 目录配置。
  func saveSettings(
    dian115Host: String,
    pansouHost: String,
    pansouBearerToken: String,
    movieCid: String,
    tvCid: String,
    deviceType: Pan115DeviceType
  ) {
    settingsStore.dian115Host = dian115Host
    settingsStore.pansouHost = pansouHost
    settingsStore.pansouBearerToken = pansouBearerToken
    settingsStore.movieCid = movieCid
    settingsStore.tvCid = tvCid
    settingsStore.deviceType = deviceType
    reloadSettingsFromStore()
  }

  /// 恢复默认服务端地址与 115 目录 CID。
  func resetSettingsToDefaults() {
    saveSettings(
      dian115Host: OmniHubSettingsStore.defaultDian115Host,
      pansouHost: OmniHubSettingsStore.defaultPansouHost,
      pansouBearerToken: "",
      movieCid: Pan115Defaults.movieCid,
      tvCid: Pan115Defaults.tvCid,
      deviceType: .web
    )
  }

  // MARK: - 115 凭证与 Keychain 管理

  /// 从独立 115 Keychain 刷新脱敏摘要与可见状态。
  func refreshPan115CredentialSnapshot() {
    let cookie = keychainStore.readCookie()
    pan115HasCookie = (cookie?.isEmpty == false)
    pan115UidSummary = keychainStore.maskedUIDSummary()
    pan115MaskedCookie = keychainStore.readMaskedCookieForDisplay()
    if !pan115HasCookie {
      pan115Status = .offline
    }
  }

  /// 向 `aps.115.com` 探针检测当前 115 Cookie 是否在线。
  @discardableResult
  func checkPan115CredentialStatus() async -> Pan115CredentialStatus {
    isCheckingPan115Status = true
    pan115StatusError = nil
    defer { isCheckingPan115Status = false }

    refreshPan115CredentialSnapshot()
    do {
      let status = try await pan115Client.checkCredentialStatus()
      pan115Status = status
      return status
    } catch {
      pan115StatusError = humanReadableError(error)
      return pan115Status
    }
  }

  /// 从编辑框保存 Cookie：脱敏文本（`***`）绝不覆盖真实 Cookie。
  @discardableResult
  func savePan115CookieFromEditor(_ input: String) throws -> Bool {
    let updated = try keychainStore.saveFromEditor(input)
    refreshPan115CredentialSnapshot()
    if updated {
      pan115Status = pan115HasCookie ? .unknown : .offline
    }
    return updated
  }

  /// 写入扫码或校验后的真实 Cookie。
  @discardableResult
  func saveVerifiedPan115Cookie(_ cookie: String) throws -> Bool {
    let saved = try keychainStore.saveVerifiedCookie(cookie)
    refreshPan115CredentialSnapshot()
    if saved {
      pan115Status = .online
    }
    return saved
  }

  /// 清除独立 Keychain 中保存的 115 Cookie。
  @discardableResult
  func clearPan115Cookie() -> Bool {
    let cleared = keychainStore.clearCookie()
    refreshPan115CredentialSnapshot()
    pan115Status = .offline
    pan115StatusError = nil
    return cleared
  }

  // MARK: - 癫影状态、签到与解锁

  /// 刷新癫影网关账号状态、积分与签到状态；返回本次状态拉取是否成功。
  @discardableResult
  func refreshDian115Status() async -> Bool {
    isRefreshingDian115Status = true
    dian115StatusError = nil
    defer { isRefreshingDian115Status = false }

    do {
      let status = try await dian115Client.status()
      dian115Status = status
      return true
    } catch {
      dian115Status = .offlineFallback
      dian115StatusError = humanReadableError(error)
      return false
    }
  }

  /// 同步本地设置并返回指定目标目录分类对应的 115 CID。
  func resolvePan115Cid(for directoryKind: OmniHubAgentMediaType) -> String {
    reloadSettingsFromStore()
    return OmniHubAgentExecutionPlan.resolveTargetCid(
      directoryKind: directoryKind,
      movieCid: movieCid,
      tvCid: tvCid
    )
  }

  /// 执行癫影每日签到并刷新账号积分状态。
  @discardableResult
  func performDian115Signin(mode: Dian115SigninMode = .normal) async -> Dian115SigninResult? {
    isSigningInDian115 = true
    dian115SigninNotice = nil
    defer { isSigningInDian115 = false }

    do {
      let result = try await dian115Client.signin(mode: mode)
      if result.isAlreadySigned {
        dian115SigninNotice = result.message ?? "今日已完成签到"
      } else {
        let bonus = result.pointsAdded > 0 ? "（+\(result.pointsAdded) 积分）" : ""
        dian115SigninNotice = (result.message ?? "签到成功") + bonus
      }
      await refreshDian115Status()
      return result
    } catch {
      dian115SigninNotice = humanReadableError(error)
      return nil
    }
  }

  /// 读取 24h 本地解锁缓存，不存在或已过期返回 `nil`。
  func cachedUnlockResult(for shareId: String) -> Dian115UnlockResult? {
    _ = unlockCacheRevision
    return unlockCache.get(shareId: shareId)
  }

  /// 发起癫影分享解锁（自动维护 24h 缓存与积分状态）。
  func unlockDian115Share(
    shareId: String,
    resourceId: String? = nil,
    turnstileToken: String? = nil,
    tmdbId: Int? = nil,
    mediaType: String? = nil,
    season: Int? = nil
  ) async throws -> Dian115UnlockResult {
    let result = try await dian115Client.unlockShare(
      shareId: shareId,
      resourceId: resourceId,
      turnstileToken: turnstileToken,
      tmdbId: tmdbId,
      mediaType: mediaType,
      season: season
    )
    unlockCacheRevision &+= 1
    await refreshDian115Status()
    return result
  }

  /// 当 Turnstile WebView 兜底拦截到已解锁响应时触发缓存版本与状态刷新。
  func notifyUnlockCacheUpdated() async {
    unlockCacheRevision &+= 1
    await refreshDian115Status()
  }

  /// 清空本地 24 小时解锁缓存。
  func clearUnlockCache() {
    unlockCache.clearAll()
    unlockCacheRevision &+= 1
  }

  // MARK: - 115 转存协调

  /// 统一执行 115 转存（网关代理优先，凭证失效立即标离线停机，其余网关故障自动回落直连）。
  func performPan115Transfer(
    mediaType: String,
    cidOverride: String? = nil,
    shareItem: Dian115ShareItem? = nil,
    shareUrl: String? = nil,
    receiveCode: String? = nil,
    magnetUrl: String? = nil,
    magnetUrls: [String] = []
  ) async throws -> Pan115TransferResult {
    do {
      let result = try await pan115Client.transfer(
        mediaType: mediaType,
        cidOverride: cidOverride,
        shareItem: shareItem,
        shareUrl: shareUrl,
        receiveCode: receiveCode,
        magnetUrl: magnetUrl,
        magnetUrls: magnetUrls
      )
      pan115Status = pan115Client.credentialStatus
      return result
    } catch let error as Pan115Error {
      switch error {
      case .missingCookie, .credentialOffline:
        pan115Status = .offline
      default:
        pan115Status = pan115Client.credentialStatus
      }
      throw error
    }
  }

  // MARK: - 错误文案映射

  /// 将底层客户端错误转换为清晰可读的中文提示。
  func humanReadableError(_ error: Error) -> String {
    if let err = error as? Dian115Error {
      switch err {
      case .invalidBaseURL(let url):
        return "癫影服务地址无效：\(url)"
      case .emptyCookies:
        return "未采集到有效的登录 Cookie，请完成登录后再试"
      case .turnstileRequired(let message):
        return message ?? "需要完成 Cloudflare Turnstile 人机验证"
      case .unlockFailed(_, let message):
        return message
      case .signinFailed(_, let message):
        return message
      case .authSessionRejected(let message):
        return "授权会话校验失败：\(message)"
      case .httpError(let statusCode, let message):
        return message.isEmpty ? "癫影服务返回 HTTP \(statusCode)" : "癫影服务异常（\(statusCode)）：\(message)"
      case .invalidJSON(let detail):
        return "癫影响应解析失败：\(detail)"
      case .networkError(_, let message):
        return "癫影网络请求失败：\(message)"
      }
    }

    if let err = error as? PansouError {
      switch err {
      case .invalidBaseURL(let url):
        return "PanSou 服务地址无效：\(url)"
      case .httpError(let statusCode, let message):
        return message.isEmpty
          ? "PanSou 返回 HTTP \(statusCode)" : "PanSou 服务异常（\(statusCode)）：\(message)"
      case .invalidJSON(let detail):
        return "PanSou 响应解析失败：\(detail)"
      case .networkError(_, let message):
        return "PanSou 网络请求失败：\(message)"
      }
    }

    if let err = error as? Pan115Error {
      switch err {
      case .missingCookie:
        return "尚未配置 115 Cookie，请先扫码登录或填写 Cookie"
      case .invalidShareURL(let url):
        return "无效的 115 分享链接：\(url)"
      case .credentialOffline(_, let message):
        return "115 登录凭证已失效：\(message)"
      case .invalidOfflineUrls(let report):
        if !report.panShareUrls.isEmpty {
          return "已拦截 \(report.panShareUrls.count) 条网盘分享链接，无有效磁力或离线链接"
        }
        if !report.invalidMagnetUrls.isEmpty {
          return "检测到 \(report.invalidMagnetUrls.count) 条残缺或无效磁力链接"
        }
        return "未找到合法的磁力、电驴或直链离线任务"
      case .httpError(let statusCode, let message):
        return message.isEmpty
          ? "115 接口返回 HTTP \(statusCode)" : "115 接口异常（\(statusCode)）：\(message)"
      case .invalidJSON(let detail):
        return "115 响应解析失败：\(detail)"
      case .networkError(_, let message):
        return "115 网络请求失败：\(message)"
      }
    }

    if let err = error as? One115QrLoginError {
      switch err {
      case .invalidURL(let url):
        return "115 扫码地址无效：\(url)"
      case .invalidTokenResponse(let message):
        return "获取 115 二维码令牌失败：\(message)"
      case .incompleteCookie:
        return "115 登录返回的 Cookie 缺少 UID/CID/SEID"
      case .maxRefreshExceeded:
        return "二维码已连续过期 3 次，请点击手动刷新重试"
      case .loginRejected(let message):
        return "115 扫码登录被拒绝：\(message)"
      case .httpError(let statusCode, let message):
        return message.isEmpty
          ? "115 扫码服务返回 HTTP \(statusCode)" : "115 扫码服务异常（\(statusCode)）：\(message)"
      case .invalidJSON(let detail):
        return "115 扫码响应解析失败：\(detail)"
      case .networkError(_, let message):
        return "115 扫码网络请求失败：\(message)"
      }
    }

    if let err = error as? Pan115KeychainError {
      switch err {
      case .osStatus(let code):
        return "115 Keychain 存储异常（OSStatus: \(code)）"
      }
    }

    return error.localizedDescription
  }
}
