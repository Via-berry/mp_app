import CryptoKit
import Foundation

/// 115 扫码登录错误类型。
public enum One115QrLoginError: Error, Sendable, Equatable {
  case invalidURL(String)
  case invalidTokenResponse(String)
  case incompleteCookie
  case maxRefreshExceeded
  case loginRejected(String)
  case httpError(statusCode: Int, message: String)
  case invalidJSON(String)
  case networkError(code: Int, message: String)
}

/// 115 扫码登录协议客户端（支持 4 设备身份、120s TTL、最多 3 次自动刷新、500ms 轮询与前台恢复补查）。
public final class One115QrLoginClient: Sendable {
  public static let tokenEndpoint = "https://qrcodeapi.115.com/api/1.0/web/1.0/token"
  public static let statusEndpoint = "https://qrcodeapi.115.com/get/status/"
  public static let loginBaseEndpoint = "https://passportapi.115.com/app/1.0"
  public static let pollInterval: Duration = .milliseconds(500)

  private let transport: OmniHubHTTPTransport
  private let now: @Sendable () -> Date
  private let deviceIdGenerator: @Sendable () -> String
  private let pollDelay: Duration
  private let sleep: @Sendable (Duration) async throws -> Void

  public init(
    configuration: URLSessionConfiguration? = nil,
    now: @escaping @Sendable () -> Date = { Date() },
    deviceIdGenerator: @escaping @Sendable () -> String = { One115QrLoginClient.randomHex32() },
    pollDelay: Duration = One115QrLoginClient.pollInterval,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.transport = OmniHubHTTPTransport(
      requestTimeout: 15,
      resourceTimeout: 20,
      configuration: configuration
    )
    self.now = now
    self.deviceIdGenerator = deviceIdGenerator
    self.pollDelay = pollDelay
    self.sleep = sleep
  }

  /// 生成 32 位随机十六进制设备 ID（基于密码学随机源 / SHA256）。
  public static func randomHex32() -> String {
    let seed = "\(UUID().uuidString)-\(UUID().uuidString)-\(Date().timeIntervalSince1970)"
    let digest = SHA256.hash(data: Data(seed.utf8))
    return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
  }

  /// 第一步：获取扫码令牌 `{uid, time, sign}`。
  public func fetchQrToken() async throws -> One115QrToken {
    guard let url = URL(string: Self.tokenEndpoint) else {
      throw One115QrLoginError.invalidURL(Self.tokenEndpoint)
    }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    let (data, http) = try await execute(request)
    guard (200..<300).contains(http.statusCode) else {
      let msg = String(data: data, encoding: .utf8) ?? ""
      throw One115QrLoginError.httpError(statusCode: http.statusCode, message: msg)
    }

    let raw: RawQrTokenEnvelope
    do {
      raw = try JSONDecoder().decode(RawQrTokenEnvelope.self, from: data)
    } catch {
      throw One115QrLoginError.invalidJSON(error.localizedDescription)
    }

    let payload = raw.data ?? RawQrTokenPayload(uid: raw.uid, time: raw.time, sign: raw.sign)
    guard let uid = payload.uid, !uid.isEmpty,
      let time = payload.time,
      let sign = payload.sign, !sign.isEmpty
    else {
      throw One115QrLoginError.invalidTokenResponse("缺少 uid/time/sign 字段")
    }

    return One115QrToken(uid: uid, time: time, sign: sign, fetchedAt: now())
  }

  /// 第二步：轮询扫码状态（`0` 等待 / `1` 已扫码 / `2` 已确认 / `-1,-2` 或 `state != true` 或超时 120s 过期）。
  public func pollStatus(token: One115QrToken) async throws -> One115QrStatus {
    if token.isExpired(now: now()) {
      return .expired
    }

    guard var components = URLComponents(string: Self.statusEndpoint) else {
      throw One115QrLoginError.invalidURL(Self.statusEndpoint)
    }
    let msTimestamp = Int64(now().timeIntervalSince1970 * 1000)
    components.queryItems = [
      URLQueryItem(name: "uid", value: token.uid),
      URLQueryItem(name: "time", value: String(token.time)),
      URLQueryItem(name: "sign", value: token.sign),
      URLQueryItem(name: "_", value: String(msTimestamp)),
    ]
    guard let url = components.url else {
      throw One115QrLoginError.invalidURL(Self.statusEndpoint)
    }

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    let (data, http) = try await execute(request)
    guard (200..<300).contains(http.statusCode) else {
      let msg = String(data: data, encoding: .utf8) ?? ""
      throw One115QrLoginError.httpError(statusCode: http.statusCode, message: msg)
    }

    let raw: RawQrStatusEnvelope
    do {
      raw = try JSONDecoder().decode(RawQrStatusEnvelope.self, from: data)
    } catch {
      throw One115QrLoginError.invalidJSON(error.localizedDescription)
    }

    if raw.state == false {
      return .expired
    }
    let code = raw.data?.status ?? raw.status ?? -1
    switch code {
    case 0: return .waiting
    case 1: return .scanned
    case 2: return .confirmed
    default: return .expired
    }
  }

  /// 第三步：确认登录后按指定设备身份换取 Cookie（必须包含 `UID`、`CID`、`SEID`）。
  public func exchangeCookie(
    uid: String,
    deviceType: Pan115DeviceType = .web,
    deviceId: String? = nil
  ) async throws -> One115QrLoginResult {
    let endpoint =
      "\(Self.loginBaseEndpoint)/\(deviceType.channel)/\(deviceType.channelVer)/login/qrcode"
    guard let url = URL(string: endpoint) else {
      throw One115QrLoginError.invalidURL(endpoint)
    }

    let resolvedDeviceId =
      (deviceId?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
      ? deviceId!.trimmingCharacters(in: .whitespacesAndNewlines)
      : deviceIdGenerator()

    var request = URLRequest(url: url)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.httpBody = OmniHubHTTPTransport.formURLEncodedData([
      ("country", "CN"),
      ("account", uid),
      ("passwd", uid),
      ("device_id", resolvedDeviceId),
      ("device", deviceType.device),
      ("os", deviceType.os),
      ("version", deviceType.version),
      ("app", deviceType.app),
    ])

    let (data, http) = try await execute(request)
    guard (200..<300).contains(http.statusCode) else {
      let msg = String(data: data, encoding: .utf8) ?? ""
      throw One115QrLoginError.httpError(statusCode: http.statusCode, message: msg)
    }

    let raw: RawQrLoginEnvelope
    do {
      raw = try JSONDecoder().decode(RawQrLoginEnvelope.self, from: data)
    } catch {
      throw One115QrLoginError.invalidJSON(error.localizedDescription)
    }

    if raw.state == false {
      throw One115QrLoginError.loginRejected(raw.error ?? raw.message ?? "115 扫码登录被拒绝")
    }

    let cookiePairs = extractCookiePairs(from: raw.data?.cookie)
    guard let uidVal = cookiePairs["UID"], !uidVal.isEmpty,
      let cidVal = cookiePairs["CID"], !cidVal.isEmpty,
      let seidVal = cookiePairs["SEID"], !seidVal.isEmpty
    else {
      throw One115QrLoginError.incompleteCookie
    }

    let orderedKeys = ["UID", "CID", "SEID"]
    var segments: [String] = orderedKeys.compactMap { key in
      cookiePairs[key].map { "\(key)=\($0)" }
    }
    for key in cookiePairs.keys.sorted() where !orderedKeys.contains(key) {
      if let value = cookiePairs[key], !value.isEmpty {
        segments.append("\(key)=\(value)")
      }
    }

    return One115QrLoginResult(
      cookieString: segments.joined(separator: "; "),
      uid: uidVal,
      cid: cidVal,
      seid: seidVal
    )
  }

  /// 完整轮询驱动器：每 500ms 轮询状态，二维码过期（120s 或服务端失效）最多自动刷新 3 次，确认后自动换取凭证。
  public func pollUntilConfirmed(
    deviceType: Pan115DeviceType = .web,
    onTokenUpdated: (@Sendable (One115QrToken, Int) -> Void)? = nil,
    onStatusChanged: (@Sendable (One115QrStatus) -> Void)? = nil
  ) async throws -> One115QrLoginResult {
    var refreshCount = 0
    var currentToken = try await fetchQrToken()
    onTokenUpdated?(currentToken, refreshCount)

    while !Task.isCancelled {
      let status = try await pollStatus(token: currentToken)
      onStatusChanged?(status)

      switch status {
      case .waiting, .scanned:
        try await sleep(pollDelay)
      case .confirmed:
        return try await exchangeCookie(uid: currentToken.uid, deviceType: deviceType)
      case .expired:
        guard refreshCount < One115QrToken.maxAutoRefreshCount else {
          throw One115QrLoginError.maxRefreshExceeded
        }
        refreshCount += 1
        currentToken = try await fetchQrToken()
        onTokenUpdated?(currentToken, refreshCount)
      }
    }
    throw CancellationError()
  }

  /// 单次补轮询入口（供 App 从后台切回 `.active` 时立即触发补查，若已确认则直接换取 Cookie）。
  public func resumePollOnce(
    token: One115QrToken,
    deviceType: Pan115DeviceType = .web
  ) async throws -> (status: One115QrStatus, result: One115QrLoginResult?) {
    let status = try await pollStatus(token: token)
    if status == .confirmed {
      let loginResult = try await exchangeCookie(uid: token.uid, deviceType: deviceType)
      return (.confirmed, loginResult)
    }
    return (status, nil)
  }

  // MARK: - 私有辅助

  private func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    do {
      return try await transport.execute(request)
    } catch let urlError as URLError {
      throw One115QrLoginError.networkError(
        code: urlError.errorCode, message: urlError.localizedDescription)
    } catch {
      throw One115QrLoginError.networkError(code: -1, message: error.localizedDescription)
    }
  }

  private func extractCookiePairs(from cookieValue: RawCookieValue?) -> [String: String] {
    switch cookieValue {
    case .dictionary(let dict):
      var normalized: [String: String] = [:]
      for (k, v) in dict {
        let trimmedKey = k.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedVal = v.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedKey.isEmpty, !trimmedVal.isEmpty {
          normalized[trimmedKey] = trimmedVal
        }
      }
      return normalized
    case .string(let raw):
      var normalized: [String: String] = [:]
      for (k, v) in Pan115KeychainStore.parseCookiePairs(raw) where !v.isEmpty {
        normalized[k] = v
      }
      return normalized
    case .none:
      return [:]
    }
  }
}

/// 115 扫码登录可测试状态机状态（含 `scenePhase` 回到 `.active` 补轮询与 3 次自动刷新）。
public enum One115QrLoginState: Sendable, Equatable {
  case idle
  case loadingToken
  case polling(token: One115QrToken, status: One115QrStatus, refreshCount: Int)
  case exchangingCookie(token: One115QrToken)
  case confirmed(One115QrLoginResult)
  case failed(One115QrLoginError)
}

/// 115 扫码登录状态机（串行化管理初始取码、单步轮询、120s 过期自动刷新与 `scenePhase` 恢复补轮询）。
public actor One115QrLoginStateMachine {
  private let client: One115QrLoginClient
  private var deviceType: Pan115DeviceType
  public private(set) var state: One115QrLoginState = .idle

  public init(client: One115QrLoginClient, deviceType: Pan115DeviceType = .web) {
    self.client = client
    self.deviceType = deviceType
  }

  /// 更新换取凭证时使用的设备身份（如用户在扫码页切换 `web`/`ios`/`android`/`tv`）。
  public func setDeviceType(_ deviceType: Pan115DeviceType) {
    self.deviceType = deviceType
  }

  /// 启动扫码会话并获取初始二维码令牌。
  @discardableResult
  public func start() async -> One115QrLoginState {
    state = .loadingToken
    do {
      let token = try await client.fetchQrToken()
      state = .polling(token: token, status: .waiting, refreshCount: 0)
    } catch let error as One115QrLoginError {
      state = .failed(error)
    } catch {
      state = .failed(.networkError(code: -1, message: error.localizedDescription))
    }
    return state
  }

  /// 执行一次状态轮询：已确认直接换取 Cookie；已过期且未达 3 次上限则自动刷新令牌。
  @discardableResult
  public func pollOnce() async -> One115QrLoginState {
    guard case .polling(let token, _, let refreshCount) = state else {
      return state
    }

    do {
      let qrStatus = try await client.pollStatus(token: token)
      switch qrStatus {
      case .waiting, .scanned:
        state = .polling(token: token, status: qrStatus, refreshCount: refreshCount)
      case .confirmed:
        state = .exchangingCookie(token: token)
        let result = try await client.exchangeCookie(uid: token.uid, deviceType: deviceType)
        state = .confirmed(result)
      case .expired:
        guard refreshCount < One115QrToken.maxAutoRefreshCount else {
          state = .failed(.maxRefreshExceeded)
          return state
        }
        let nextToken = try await client.fetchQrToken()
        state = .polling(token: nextToken, status: .waiting, refreshCount: refreshCount + 1)
      }
    } catch let error as One115QrLoginError {
      state = .failed(error)
    } catch {
      state = .failed(.networkError(code: -1, message: error.localizedDescription))
    }
    return state
  }

  /// 响应 SwiftUI `scenePhase` 恢复为 `.active`：仅在活跃轮询态立即补发一次状态轮询，防止后台暂停导致遗漏授权。
  @discardableResult
  public func handleSceneDidBecomeActive() async -> One115QrLoginState {
    guard case .polling = state else {
      return state
    }
    return await pollOnce()
  }

  /// 重置状态机为初始 `.idle`。
  public func reset() {
    state = .idle
  }
}

// MARK: - 115 扫码原始 JSON 解码模型

private struct RawQrTokenEnvelope: Decodable {
  let uid: String?
  let time: Int64?
  let sign: String?
  let data: RawQrTokenPayload?

  private enum CodingKeys: String, CodingKey {
    case uid
    case time
    case sign
    case data
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    uid = try container.decodeIfPresent(String.self, forKey: .uid)
    time = try container.decodeFlexibleInt64IfPresent(forKey: .time)
    sign = try container.decodeIfPresent(String.self, forKey: .sign)
    data = try container.decodeIfPresent(RawQrTokenPayload.self, forKey: .data)
  }
}

private struct RawQrTokenPayload: Decodable {
  let uid: String?
  let time: Int64?
  let sign: String?

  private enum CodingKeys: String, CodingKey {
    case uid
    case time
    case sign
  }

  init(uid: String?, time: Int64?, sign: String?) {
    self.uid = uid
    self.time = time
    self.sign = sign
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    uid = try container.decodeIfPresent(String.self, forKey: .uid)
    time = try container.decodeFlexibleInt64IfPresent(forKey: .time)
    sign = try container.decodeIfPresent(String.self, forKey: .sign)
  }
}

private struct RawQrStatusEnvelope: Decodable {
  let state: Bool?
  let status: Int?
  let data: RawQrStatusData?

  private enum CodingKeys: String, CodingKey {
    case state
    case status
    case data
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    state = try container.decodeFlexibleBoolIfPresent(forKey: .state)
    status = try container.decodeFlexibleIntIfPresent(forKey: .status)
    data = try container.decodeIfPresent(RawQrStatusData.self, forKey: .data)
  }
}

private struct RawQrStatusData: Decodable {
  let status: Int?

  private enum CodingKeys: String, CodingKey {
    case status
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    status = try container.decodeFlexibleIntIfPresent(forKey: .status)
  }
}

private struct RawQrLoginEnvelope: Decodable {
  let state: Bool?
  let error: String?
  let message: String?
  let data: RawQrLoginData?

  private enum CodingKeys: String, CodingKey {
    case state
    case error
    case message
    case data
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    state = try container.decodeFlexibleBoolIfPresent(forKey: .state)
    error = try container.decodeIfPresent(String.self, forKey: .error)
    message = try container.decodeIfPresent(String.self, forKey: .message)
    data = try container.decodeIfPresent(RawQrLoginData.self, forKey: .data)
  }
}

private struct RawQrLoginData: Decodable {
  let cookie: RawCookieValue?
}

private enum RawCookieValue: Decodable {
  case dictionary([String: String])
  case string(String)

  init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if let dict = try? container.decode([String: String].self) {
      self = .dictionary(dict)
    } else if let jsonDict = try? container.decode([String: OmniJSONValue].self) {
      var mapped: [String: String] = [:]
      for (k, v) in jsonDict {
        switch v {
        case .string(let str): mapped[k] = str
        case .int(let num): mapped[k] = String(num)
        case .double(let num): mapped[k] = String(num)
        default: break
        }
      }
      self = .dictionary(mapped)
    } else if let str = try? container.decode(String.self) {
      self = .string(str)
    } else {
      throw DecodingError.typeMismatch(
        RawCookieValue.self,
        DecodingError.Context(
          codingPath: decoder.codingPath, debugDescription: "cookie 字段既非字典也非字符串")
      )
    }
  }
}
