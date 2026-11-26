import Foundation

/// 癫影 115 网关客户端错误类型。
public enum Dian115Error: Error, Sendable, Equatable {
  case invalidBaseURL(String)
  case emptyCookies
  case turnstileRequired(message: String?)
  case unlockFailed(code: String, message: String)
  case signinFailed(code: String, message: String)
  case authSessionRejected(message: String)
  case httpError(statusCode: Int, message: String)
  case invalidJSON(String)
  case networkError(code: Int, message: String)
}

/// 癫影 115 网关客户端（`Dian115Client`），使用独立 `.ephemeral` 网络会话，100% 复用原后端契约。
public final class Dian115Client: Sendable {
  public static let defaultUserAgent = "OmnihubMobile/1.0"

  private let baseURLProvider: @Sendable () -> String
  private let transport: OmniHubHTTPTransport
  private let sessionAuthTransport: OmniHubHTTPTransport
  private let unlockCache: UnlockCache?
  private let authSessionRetryDelay: Duration
  private let sleep: @Sendable (Duration) async throws -> Void

  var authTransportTimeouts: (request: TimeInterval, resource: TimeInterval) {
    (sessionAuthTransport.requestTimeout, sessionAuthTransport.resourceTimeout)
  }

  /// 使用 `OmniHubSettingsStore` 与可选 `UnlockCache` 创建生产或测试客户端。
  public init(
    settings: OmniHubSettingsStore = OmniHubSettingsStore(),
    unlockCache: UnlockCache? = nil,
    configuration: URLSessionConfiguration? = nil,
    authSessionRetryDelay: Duration = .seconds(1),
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.baseURLProvider = { settings.dian115Host }
    self.transport = OmniHubHTTPTransport(
      requestTimeout: 20,
      resourceTimeout: 30,
      configuration: configuration
    )
    self.sessionAuthTransport = OmniHubHTTPTransport(
      requestTimeout: 10,
      resourceTimeout: 20,
      configuration: configuration
    )
    self.unlockCache = unlockCache
    self.authSessionRetryDelay = authSessionRetryDelay
    self.sleep = sleep
  }

  /// 使用固定基准地址创建客户端（便于单测或定制注入）。
  public init(
    baseURL: String,
    unlockCache: UnlockCache? = nil,
    configuration: URLSessionConfiguration? = nil,
    authSessionRetryDelay: Duration = .seconds(1),
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.baseURLProvider = { baseURL }
    self.transport = OmniHubHTTPTransport(
      requestTimeout: 20,
      resourceTimeout: 30,
      configuration: configuration
    )
    self.sessionAuthTransport = OmniHubHTTPTransport(
      requestTimeout: 10,
      resourceTimeout: 20,
      configuration: configuration
    )
    self.unlockCache = unlockCache
    self.authSessionRetryDelay = authSessionRetryDelay
    self.sleep = sleep
  }

  /// 健康检查：`GET /health`。
  public func health() async throws -> Dian115HealthResponse {
    let request = try makeRequest(path: "/health", method: "GET")
    return try await sendAndDecode(request, via: transport)
  }

  /// 账号状态与积分查询：`GET /api/status`。
  public func status() async throws -> Dian115StatusResponse {
    let request = try makeRequest(path: "/api/status", method: "GET")
    return try await sendAndDecode(request, via: transport)
  }

  /// 影视检索：`GET /api/search?q=...&page=...`。
  public func search(query: String, page: Int = 1) async throws -> Dian115SearchResponse {
    let items = [
      URLQueryItem(name: "q", value: query),
      URLQueryItem(name: "page", value: String(max(1, page))),
    ]
    let request = try makeRequest(path: "/api/search", method: "GET", queryItems: items)
    return try await sendAndDecode(request, via: transport)
  }

  /// 候选分享列表：`GET /api/media/shares?tmdb_id=...&media_type=...[&season=...]`；已解锁条目自动刷新 24h TTL 缓存。
  public func mediaShares(
    tmdbId: Int,
    mediaType: String,
    season: Int? = nil
  ) async throws -> Dian115MediaSharesResponse {
    var items = [
      URLQueryItem(name: "tmdb_id", value: String(tmdbId)),
      URLQueryItem(name: "media_type", value: mediaType),
    ]
    if let season {
      items.append(URLQueryItem(name: "season", value: String(season)))
    }
    let request = try makeRequest(path: "/api/media/shares", method: "GET", queryItems: items)
    let response: Dian115MediaSharesResponse = try await sendAndDecode(request, via: transport)

    if let unlockCache {
      for share in response.shares where share.isUnlocked {
        if let unlockResult = share.asUnlockResult() {
          unlockCache.set(unlockResult, for: share.id)
        }
      }
    }
    return response
  }

  /// 查询影视候选分享；当缺失 `tmdb_id` 时先按片名调用 `/api/search` 并取首条 `tmdb_id` 兜底。
  public func mediaSharesWithFallback(
    title: String,
    tmdbId: Int?,
    mediaType: String,
    season: Int? = nil
  ) async throws -> (tmdbId: Int, response: Dian115MediaSharesResponse) {
    let resolvedTmdbId: Int
    if let tmdbId, tmdbId > 0 {
      resolvedTmdbId = tmdbId
    } else {
      let searchResponse = try await search(query: title, page: 1)
      guard let firstId = searchResponse.results.first?.tmdbId, firstId > 0 else {
        return (
          0,
          Dian115MediaSharesResponse(
            availableSeasons: [], sharesCount: 0, totalSharesCount: 0, shares: [])
        )
      }
      resolvedTmdbId = firstId
    }
    let shares = try await mediaShares(tmdbId: resolvedTmdbId, mediaType: mediaType, season: season)
    return (resolvedTmdbId, shares)
  }

  /// 资源解锁：`POST /api/shares/unlock`；支持 Turnstile 拦截、缺链接回退重查与 24h 缓存写入。
  public func unlockShare(
    shareId: String,
    resourceId: String? = nil,
    turnstileToken: String? = nil,
    tmdbId: Int? = nil,
    mediaType: String? = nil,
    season: Int? = nil
  ) async throws -> Dian115UnlockResult {
    let body = Dian115UnlockRequest(
      shareId: shareId,
      resourceId: resourceId,
      turnstileToken: turnstileToken,
      tmdbId: tmdbId,
      mediaType: mediaType,
      season: season
    )
    var request = try makeRequest(path: "/api/shares/unlock", method: "POST")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(body)

    var result: Dian115UnlockResult = try await sendAndDecode(request, via: transport)

    if result.isTurnstileRequired {
      throw Dian115Error.turnstileRequired(message: result.message ?? result.detail)
    }

    if (result.code == "ok" || result.code == "success") && !result.hasValidLink,
      let tmdbId, let mediaType
    {
      if let sharesResp = try? await mediaShares(
        tmdbId: tmdbId, mediaType: mediaType, season: season),
        let matched = sharesResp.shares.first(where: { $0.id == shareId }),
        let fallback = matched.asUnlockResult()
      {
        result = Dian115UnlockResult(
          code: result.code,
          message: result.message,
          detail: result.detail,
          shareUrl: fallback.shareUrl,
          shareCode: fallback.shareCode.isEmpty ? result.shareCode : fallback.shareCode,
          receiveCode: fallback.receiveCode.isEmpty ? result.receiveCode : fallback.receiveCode,
          magnetUrl: fallback.magnetUrl,
          urls: fallback.urls,
          pointsCost: result.pointsCost,
          unlockedAtTimestamp: result.unlockedAtTimestamp
        )
      }
    }

    guard result.isSuccess else {
      throw Dian115Error.unlockFailed(
        code: result.code,
        message: result.message ?? result.detail ?? "解锁失败"
      )
    }

    unlockCache?.set(result, for: shareId)
    _ = try? await status()
    return result
  }

  /// 每日签到：`POST /api/signin`（区分 `ok` 与 `already_signed`，失败如实报错）。
  public func signin(mode: Dian115SigninMode = .normal) async throws -> Dian115SigninResult {
    var request = try makeRequest(path: "/api/signin", method: "POST")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(["mode": mode.rawValue])

    let result: Dian115SigninResult = try await sendAndDecode(request, via: transport)
    guard result.isSuccess else {
      throw Dian115Error.signinFailed(
        code: result.code,
        message: result.message ?? "签到失败"
      )
    }
    return result
  }

  /// 预取网关授权 Cookie：`GET /api/auth/cookies`。
  public func fetchAuthCookies() async throws -> Dian115AuthCookiesResponse {
    let request = try makeRequest(path: "/api/auth/cookies", method: "GET")
    return try await sendAndDecode(request, via: transport)
  }

  /// 回传登录会话：`POST /api/auth/session`；禁止提交空 cookies；发送 10s / 接收 20s 超时且网络故障自动间隔 1s 重试 1 次。
  public func submitAuthSession(
    cookies: [Dian115AuthCookieItem],
    userData: [String: OmniJSONValue]? = nil,
    cookieString: String? = nil
  ) async throws -> Dian115AuthSessionResponse {
    guard !cookies.isEmpty else {
      throw Dian115Error.emptyCookies
    }
    var request = try makeRequest(path: "/api/auth/session", method: "POST")
    request.timeoutInterval = 10
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(
      Dian115AuthSessionRequest(
        cookies: cookies,
        userData: userData,
        cookieString: cookieString
      )
    )

    var lastError: Error?
    for attempt in 0..<2 {
      do {
        let response: Dian115AuthSessionResponse = try await sendAndDecode(
          request, via: sessionAuthTransport)
        guard response.success else {
          throw Dian115Error.authSessionRejected(
            message: response.message ?? response.detail ?? "登录会话校验未通过"
          )
        }
        return response
      } catch let error as Dian115Error {
        if case .networkError(let code, _) = error,
          OmniHubHTTPTransport.isTransientURLErrorCode(code),
          attempt == 0
        {
          lastError = error
          try await sleep(authSessionRetryDelay)
          continue
        }
        throw error
      } catch {
        if OmniHubHTTPTransport.isTransientNetworkError(error), attempt == 0 {
          lastError = error
          try await sleep(authSessionRetryDelay)
          continue
        }
        throw error
      }
    }
    throw lastError ?? Dian115Error.authSessionRejected(message: "登录会话提交失败")
  }

  /// 115 转存网关代理：`POST /api/pan115/transfer`。
  public func transferToPan115(
    _ payload: Pan115TransferRequest
  ) async throws -> Pan115TransferResponse {
    var request = try makeRequest(path: "/api/pan115/transfer", method: "POST")
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.httpBody = try JSONEncoder().encode(payload)
    return try await sendAndDecode(request, via: transport)
  }

  // MARK: - 私有请求构造与解码

  private func makeRequest(
    path: String,
    method: String,
    queryItems: [URLQueryItem] = []
  ) throws -> URLRequest {
    let baseURL = baseURLProvider()
    guard
      let url = OmniHubHTTPTransport.buildURL(
        baseURLString: baseURL, path: path, queryItems: queryItems)
    else {
      throw Dian115Error.invalidBaseURL(baseURL)
    }
    var request = URLRequest(url: url)
    request.httpMethod = method
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
    return request
  }

  private func sendAndDecode<T: Decodable>(
    _ request: URLRequest,
    via activeTransport: OmniHubHTTPTransport
  ) async throws -> T {
    let data: Data
    let http: HTTPURLResponse
    do {
      (data, http) = try await activeTransport.execute(request)
    } catch let urlError as URLError {
      throw Dian115Error.networkError(
        code: urlError.errorCode, message: urlError.localizedDescription)
    } catch {
      throw Dian115Error.networkError(code: -1, message: error.localizedDescription)
    }

    guard (200..<300).contains(http.statusCode) else {
      let bodyText = String(data: data, encoding: .utf8) ?? ""
      throw Dian115Error.httpError(statusCode: http.statusCode, message: bodyText)
    }

    do {
      return try JSONDecoder().decode(T.self, from: data)
    } catch {
      throw Dian115Error.invalidJSON(error.localizedDescription)
    }
  }
}
