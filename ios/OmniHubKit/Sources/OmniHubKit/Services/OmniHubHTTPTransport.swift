import Foundation

/// 独立隔离的 HTTP 传输辅助器，确保使用 `.ephemeral` 会话，不共享系统 Cookie、凭据或缓存。
final class OmniHubHTTPTransport: Sendable {
  let session: URLSession
  private let ownsSession: Bool

  /// 创建隔离的临时 `URLSession`；测试可注入带 `MockURLProtocol` 的配置。
  init(
    requestTimeout: TimeInterval = 20,
    resourceTimeout: TimeInterval = 30,
    configuration: URLSessionConfiguration? = nil
  ) {
    let config = (configuration?.copy() as? URLSessionConfiguration) ?? .ephemeral
    config.httpShouldSetCookies = false
    config.httpCookieStorage = nil
    config.urlCredentialStorage = nil
    config.urlCache = nil
    config.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
    config.waitsForConnectivity = false
    config.timeoutIntervalForRequest = requestTimeout
    config.timeoutIntervalForResource = resourceTimeout
    self.session = URLSession(configuration: config)
    self.ownsSession = true
  }

  /// 直接包装测试提供的 `URLSession`。
  init(session: URLSession) {
    self.session = session
    self.ownsSession = false
  }

  deinit {
    if ownsSession {
      session.invalidateAndCancel()
    }
  }

  var requestTimeout: TimeInterval {
    session.configuration.timeoutIntervalForRequest
  }

  var resourceTimeout: TimeInterval {
    session.configuration.timeoutIntervalForResource
  }

  /// 执行请求并校验 HTTP 状态码，返回原始响应体与 `HTTPURLResponse`。
  func execute(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    let (data, response) = try await session.data(for: request)
    guard let http = response as? HTTPURLResponse else {
      throw OmniHubTransportError.invalidResponse
    }
    return (data, http)
  }

  /// 判断错误是否属于连接或超时类可重试故障。
  static func isTransientNetworkError(_ error: Error) -> Bool {
    guard let urlError = error as? URLError else { return false }
    return isTransientURLErrorCode(urlError.errorCode)
  }

  /// 判断 `URLError.errorCode` 是否属于连接或超时类可重试故障。
  static func isTransientURLErrorCode(_ errorCode: Int) -> Bool {
    guard let code = URLError.Code(rawValue: errorCode) as URLError.Code? else { return false }
    switch code {
    case .timedOut, .cannotFindHost, .cannotConnectToHost, .networkConnectionLost,
      .dnsLookupFailed, .notConnectedToInternet, .internationalRoamingOff,
      .dataNotAllowed, .cannotLoadFromNetwork:
      return true
    default:
      return false
    }
  }

  /// 构造 `application/x-www-form-urlencoded` 表单请求体。
  static func formURLEncodedData(_ pairs: [(String, String)]) -> Data {
    let allowed = CharacterSet(
      charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~"
    )
    let encoded = pairs.map { key, value in
      let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
      let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
      return "\(k)=\(v)"
    }.joined(separator: "&")
    return Data(encoded.utf8)
  }

  /// 安全拼接基准 URL 与相对路径，并附带 Query 参数。
  static func buildURL(
    baseURLString: String,
    path: String,
    queryItems: [URLQueryItem] = []
  ) -> URL? {
    var trimmed = baseURLString.trimmingCharacters(in: .whitespacesAndNewlines)
    while trimmed.hasSuffix("/") {
      trimmed.removeLast()
    }
    let normalizedPath = path.hasPrefix("/") ? path : "/\(path)"
    guard var components = URLComponents(string: "\(trimmed)\(normalizedPath)") else {
      return nil
    }
    if !queryItems.isEmpty {
      var existing = components.queryItems ?? []
      existing.append(contentsOf: queryItems)
      components.queryItems = existing
    }
    return components.url
  }
}

/// 底层传输层异常。
enum OmniHubTransportError: Error, Sendable, Equatable {
  case invalidResponse
}
