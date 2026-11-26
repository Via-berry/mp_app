import Foundation

/// PanSou 客户端错误类型。
public enum PansouError: Error, Sendable, Equatable {
  case invalidBaseURL(String)
  case httpError(statusCode: Int, message: String)
  case invalidJSON(String)
  case networkError(code: Int, message: String)
}

/// PanSou 网盘聚合搜索与 115 免登快照测容客户端。
public final class PansouClient: Sendable {
  public static let defaultUserAgent = "OmnihubMobile/1.0"
  public static let shareSnapBaseURL = "https://webapi.115.com/share/snap"
  public static let snapConcurrencyLimit = 3

  private let baseURLProvider: @Sendable () -> String
  private let bearerTokenProvider: @Sendable () -> String
  private let healthTransport: OmniHubHTTPTransport
  private let searchTransport: OmniHubHTTPTransport
  private let snapTransport: OmniHubHTTPTransport
  private let batchDelay: Duration
  private let sleep: @Sendable (Duration) async throws -> Void
  private let snapCacheLock = NSLock()
  private let snapCacheBox: SnapCacheBox

  var healthTransportTimeouts: (request: TimeInterval, resource: TimeInterval) {
    (healthTransport.requestTimeout, healthTransport.resourceTimeout)
  }

  private final class SnapCacheBox: @unchecked Sendable {
    var cache: [String: Pan115ShareSnapInfo] = [:]
  }

  /// 使用 `OmniHubSettingsStore` 初始化客户端。
  public init(
    settings: OmniHubSettingsStore = OmniHubSettingsStore(),
    configuration: URLSessionConfiguration? = nil,
    snapBatchDelay: Duration = .milliseconds(150),
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.baseURLProvider = { settings.pansouHost }
    self.bearerTokenProvider = { settings.pansouBearerToken }
    self.healthTransport = OmniHubHTTPTransport(
      requestTimeout: 4,
      resourceTimeout: 4,
      configuration: configuration
    )
    self.searchTransport = OmniHubHTTPTransport(
      requestTimeout: 20,
      resourceTimeout: 30,
      configuration: configuration
    )
    self.snapTransport = OmniHubHTTPTransport(
      requestTimeout: 12,
      resourceTimeout: 15,
      configuration: configuration
    )
    self.batchDelay = snapBatchDelay
    self.sleep = sleep
    self.snapCacheBox = SnapCacheBox()
  }

  /// 使用显式地址与可选 Bearer Token 初始化客户端。
  public init(
    baseURL: String,
    bearerToken: String = "",
    configuration: URLSessionConfiguration? = nil,
    snapBatchDelay: Duration = .milliseconds(150),
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.baseURLProvider = { baseURL }
    self.bearerTokenProvider = { bearerToken }
    self.healthTransport = OmniHubHTTPTransport(
      requestTimeout: 4,
      resourceTimeout: 4,
      configuration: configuration
    )
    self.searchTransport = OmniHubHTTPTransport(
      requestTimeout: 20,
      resourceTimeout: 30,
      configuration: configuration
    )
    self.snapTransport = OmniHubHTTPTransport(
      requestTimeout: 12,
      resourceTimeout: 15,
      configuration: configuration
    )
    self.batchDelay = snapBatchDelay
    self.sleep = sleep
    self.snapCacheBox = SnapCacheBox()
  }

  /// 健康检查：`GET /api/health`（严格 4s 收发超时）。
  public func health() async throws -> PansouHealthResponse {
    var request = try makeRequest(path: "/api/health", queryItems: [])
    request.timeoutInterval = 4
    let (data, http) = try await execute(request, via: healthTransport)
    guard (200..<300).contains(http.statusCode) else {
      let msg = String(data: data, encoding: .utf8) ?? ""
      throw PansouError.httpError(statusCode: http.statusCode, message: msg)
    }
    do {
      return try JSONDecoder().decode(PansouHealthResponse.self, from: data)
    } catch {
      throw PansouError.invalidJSON(error.localizedDescription)
    }
  }

  /// 网盘聚合搜索：`GET /api/search?kw=...&res=merge[&cloud_types=...][&refresh=true]`。
  public func search(
    keyword: String,
    cloudTypes: [String]? = nil,
    refresh: Bool = false
  ) async throws -> PansouSearchResponse {
    var queryItems = [
      URLQueryItem(name: "kw", value: keyword),
      URLQueryItem(name: "res", value: "merge"),
    ]
    if let cloudTypes {
      let cleaned = cloudTypes.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
        .filter { !$0.isEmpty }
      if !cleaned.isEmpty {
        queryItems.append(URLQueryItem(name: "cloud_types", value: cleaned.joined(separator: ",")))
      }
    }
    if refresh {
      queryItems.append(URLQueryItem(name: "refresh", value: "true"))
    }

    let request = try makeRequest(path: "/api/search", queryItems: queryItems)
    let (data, http) = try await execute(request, via: searchTransport)
    guard (200..<300).contains(http.statusCode) else {
      let msg = String(data: data, encoding: .utf8) ?? ""
      throw PansouError.httpError(statusCode: http.statusCode, message: msg)
    }

    let envelope: RawSearchEnvelope
    do {
      envelope = try JSONDecoder().decode(RawSearchEnvelope.self, from: data)
    } catch {
      throw PansouError.invalidJSON(error.localizedDescription)
    }

    return buildSearchResponse(from: envelope)
  }

  /// 115 分享免登快照测容（支持内存缓存）。
  public func fetchShareSnap(
    shareCode: String,
    receiveCode: String? = nil
  ) async throws -> Pan115ShareSnapInfo {
    let cleanCode = shareCode.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanPwd = receiveCode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let cacheKey = "\(cleanCode)|\(cleanPwd)"

    if let cached = readSnapCache(forKey: cacheKey) {
      return cached
    }

    var queryItems = [URLQueryItem(name: "share_code", value: cleanCode)]
    if !cleanPwd.isEmpty {
      queryItems.append(URLQueryItem(name: "receive_code", value: cleanPwd))
    }
    guard var components = URLComponents(string: Self.shareSnapBaseURL) else {
      throw PansouError.invalidBaseURL(Self.shareSnapBaseURL)
    }
    components.queryItems = queryItems
    guard let url = components.url else {
      throw PansouError.invalidBaseURL(Self.shareSnapBaseURL)
    }

    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")

    let (data, http) = try await execute(request, via: snapTransport)
    guard (200..<300).contains(http.statusCode) else {
      let msg = String(data: data, encoding: .utf8) ?? ""
      throw PansouError.httpError(statusCode: http.statusCode, message: msg)
    }

    let rawSnap: RawShareSnapResponse
    do {
      rawSnap = try JSONDecoder().decode(RawShareSnapResponse.self, from: data)
    } catch {
      throw PansouError.invalidJSON(error.localizedDescription)
    }

    let info: Pan115ShareSnapInfo
    if rawSnap.state == true {
      let fileSize = rawSnap.data?.shareinfo?.fileSize ?? 0
      info = Pan115ShareSnapInfo(
        isValid: true,
        shareCode: cleanCode,
        title: rawSnap.data?.shareinfo?.shareTitle,
        fileSizeBytes: fileSize,
        formattedSize: PansouMetadataParser.formatByteSize(fileSize),
        fileCount: rawSnap.data?.count ?? 0,
        errorMessage: nil
      )
    } else {
      let errText = rawSnap.error?.trimmingCharacters(in: .whitespacesAndNewlines)
      info = Pan115ShareSnapInfo(
        isValid: false,
        shareCode: cleanCode,
        errorMessage: (errText?.isEmpty == false) ? errText : "分享已失效"
      )
    }

    writeSnapCache(info, forKey: cacheKey)
    return info
  }

  /// 批量 115 分享测容：并发上限 3，批次间隔 150ms，带内存缓存。
  public func probeShareSnapshots(
    _ targets: [(shareCode: String, receiveCode: String?)]
  ) async -> [String: Pan115ShareSnapInfo] {
    var results: [String: Pan115ShareSnapInfo] = [:]
    var pending: [(shareCode: String, receiveCode: String?)] = []
    var seen = Set<String>()

    for target in targets {
      let code = target.shareCode.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !code.isEmpty, seen.insert(code).inserted else { continue }
      let pwd = target.receiveCode?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
      if let cached = readSnapCache(forKey: "\(code)|\(pwd)") {
        results[code] = cached
      } else {
        pending.append((code, pwd.isEmpty ? nil : pwd))
      }
    }

    var index = 0
    while index < pending.count {
      let end = min(index + Self.snapConcurrencyLimit, pending.count)
      let batch = Array(pending[index..<end])
      let batchResults = await withTaskGroup(of: (String, Pan115ShareSnapInfo?).self) { group in
        for item in batch {
          group.addTask {
            let info = try? await self.fetchShareSnap(
              shareCode: item.shareCode,
              receiveCode: item.receiveCode
            )
            return (item.shareCode, info)
          }
        }
        var collected: [(String, Pan115ShareSnapInfo)] = []
        for await (code, info) in group {
          if let info {
            collected.append((code, info))
          }
        }
        return collected
      }
      for (code, info) in batchResults {
        results[code] = info
      }
      index = end
      if index < pending.count {
        try? await sleep(batchDelay)
      }
    }
    return results
  }

  /// 清空 115 分享快照内存缓存。
  public func clearShareSnapCache() {
    snapCacheLock.lock()
    snapCacheBox.cache.removeAll()
    snapCacheLock.unlock()
  }

  // MARK: - 私有解析与辅助

  private func buildSearchResponse(from envelope: RawSearchEnvelope) -> PansouSearchResponse {
    let merged = envelope.data?.mergedByType ?? [:]

    // 1. 按预置渠道顺序提取，并完整保留未在列表内的其余渠道。
    var sourceChannelKeys: [String] = []
    var seenKeys = Set<String>()
    for type in PansouItemType.extractionOrder {
      if merged[type.rawValue] != nil, seenKeys.insert(type.rawValue).inserted {
        sourceChannelKeys.append(type.rawValue)
      }
    }
    for extraKey in merged.keys.sorted() where seenKeys.insert(extraKey).inserted {
      sourceChannelKeys.append(extraKey)
    }

    var items: [PansouItem] = []
    var grouped: [PansouItemType: [PansouItem]] = [:]
    var globalIndex = 0

    for channelKey in sourceChannelKeys {
      let rawList = merged[channelKey] ?? []
      for raw in rawList {
        globalIndex += 1
        let resolvedType = PansouItemType.fromRaw(raw.url, fallbackType: channelKey)
        let explicitPwd = raw.password?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let resolvedPwd =
          !explicitPwd.isEmpty ? explicitPwd : OfflineUrlValidator.extractReceiveCode(from: raw.url)
        let noteText = raw.note ?? ""
        let metadata = PansouMetadataParser.parse(note: noteText, url: raw.url)
        // 严格隔离：magnetUrl 仅在协议为 magnet/ed2k 时取主 url，绝不从 raw.urls 采集！
        let magnetOnly: String? =
          (resolvedType == .magnet || resolvedType == .ed2k) ? raw.url : nil

        let item = PansouItem(
          id: "\(resolvedType.rawValue)#\(globalIndex)#\(raw.url.hashValue)",
          type: resolvedType,
          url: raw.url,
          urls: raw.urls ?? [],
          password: resolvedPwd,
          note: noteText,
          datetime: raw.datetime ?? "",
          source: raw.source ?? "",
          images: raw.images ?? [],
          metadata: metadata,
          magnetUrl: magnetOnly
        )
        items.append(item)
        grouped[resolvedType, default: []].append(item)
      }
    }

    var orderedChannels: [PansouItemType] = []
    var seenTypes = Set<PansouItemType>()
    for type in PansouItemType.extractionOrder {
      if grouped[type]?.isEmpty == false, seenTypes.insert(type).inserted {
        orderedChannels.append(type)
      }
    }
    for type in grouped.keys.sorted(by: { $0.rawValue < $1.rawValue })
    where seenTypes.insert(type).inserted {
      orderedChannels.append(type)
    }

    let total = envelope.data?.total ?? items.count
    return PansouSearchResponse(
      total: total,
      items: items,
      groupedByType: grouped,
      orderedChannels: orderedChannels
    )
  }

  private func makeRequest(path: String, queryItems: [URLQueryItem]) throws -> URLRequest {
    let baseURL = baseURLProvider()
    guard
      let url = OmniHubHTTPTransport.buildURL(
        baseURLString: baseURL, path: path, queryItems: queryItems)
    else {
      throw PansouError.invalidBaseURL(baseURL)
    }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue("application/json", forHTTPHeaderField: "Accept")
    request.setValue(Self.defaultUserAgent, forHTTPHeaderField: "User-Agent")
    let token = bearerTokenProvider().trimmingCharacters(in: .whitespacesAndNewlines)
    if !token.isEmpty {
      request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
    }
    return request
  }

  private func execute(
    _ request: URLRequest,
    via transport: OmniHubHTTPTransport
  ) async throws -> (Data, HTTPURLResponse) {
    do {
      return try await transport.execute(request)
    } catch let urlError as URLError {
      throw PansouError.networkError(
        code: urlError.errorCode, message: urlError.localizedDescription)
    } catch {
      throw PansouError.networkError(code: -1, message: error.localizedDescription)
    }
  }

  private func readSnapCache(forKey key: String) -> Pan115ShareSnapInfo? {
    snapCacheLock.lock()
    defer { snapCacheLock.unlock() }
    return snapCacheBox.cache[key]
  }

  private func writeSnapCache(_ info: Pan115ShareSnapInfo, forKey key: String) {
    snapCacheLock.lock()
    snapCacheBox.cache[key] = info
    snapCacheLock.unlock()
  }
}

// MARK: - PanSou & 115 快照原始 JSON 模型

private struct RawSearchEnvelope: Decodable {
  let code: Int?
  let message: String?
  let data: RawSearchData?
}

private struct RawSearchData: Decodable {
  let total: Int?
  let mergedByType: [String: [PansouRawItem]]?

  private enum CodingKeys: String, CodingKey {
    case total
    case mergedByType = "merged_by_type"
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    total = try container.decodeFlexibleIntIfPresent(forKey: .total)
    mergedByType = try container.decodeIfPresent([String: [PansouRawItem]].self, forKey: .mergedByType)
  }
}

private struct RawShareSnapResponse: Decodable {
  let state: Bool?
  let error: String?
  let data: RawShareSnapData?

  private enum CodingKeys: String, CodingKey {
    case state
    case error
    case data
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    state = try container.decodeFlexibleBoolIfPresent(forKey: .state)
    error = try container.decodeIfPresent(String.self, forKey: .error)
    data = try container.decodeIfPresent(RawShareSnapData.self, forKey: .data)
  }
}

private struct RawShareSnapData: Decodable {
  let shareinfo: RawShareSnapInfo?
  let count: Int?

  private enum CodingKeys: String, CodingKey {
    case shareinfo
    case count
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    shareinfo = try container.decodeIfPresent(RawShareSnapInfo.self, forKey: .shareinfo)
    count = try container.decodeFlexibleIntIfPresent(forKey: .count)
  }
}

private struct RawShareSnapInfo: Decodable {
  let shareTitle: String?
  let fileSize: Int64?

  private enum CodingKeys: String, CodingKey {
    case shareTitle = "share_title"
    case fileSize = "file_size"
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    shareTitle = try container.decodeIfPresent(String.self, forKey: .shareTitle)
    fileSize = try container.decodeFlexibleInt64IfPresent(forKey: .fileSize)
  }
}
