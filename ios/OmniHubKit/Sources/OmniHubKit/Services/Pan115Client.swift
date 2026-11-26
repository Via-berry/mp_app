import Foundation

/// 115 直连与转存客户端错误类型。
public enum Pan115Error: Error, Sendable, Equatable {
  case missingCookie
  case invalidShareURL(String)
  case credentialOffline(errno: Int?, message: String)
  case invalidOfflineUrls(OfflineUrlCollectionResult)
  case httpError(statusCode: Int, message: String)
  case invalidJSON(String)
  case networkError(code: Int, message: String)
}

/// 115 网盘凭证探针、网关代理转存与直连兜底客户端。
public final class Pan115Client: Sendable {
  public static let probeURLString =
    "https://aps.115.com/natsort/files.php?aid=1&cid=0&offset=0&show_dir=1&limit=1&format=json"
  public static let directOfflineURLString = "https://115.com/web/lixian/?ct=lixian&ac=add_task_url"
  public static let directShareSnapURLString = "https://webapi.115.com/share/snap"
  public static let directShareReceiveURLString = "https://webapi.115.com/share/receive"
  public static let defaultOfflineThrottleDelay: Duration = .milliseconds(120)

  private static let invalidCredentialErrnos: Set<Int> = [990002, 4_100_026, 911]
  private static let directInvalidCredentialErrnos: Set<Int> = [911, 990002]
  private static let invalidCredentialKeywords = ["未登录", "验证账号", "登录已超时"]

  private let keychainStore: Pan115KeychainStore
  private let settingsStore: OmniHubSettingsStore
  private let dian115Client: Dian115Client
  private let transport: OmniHubHTTPTransport
  private let offlineThrottleDelay: Duration
  private let sleep: @Sendable (Duration) async throws -> Void
  private let statusLock = NSLock()
  private let statusBox = StatusBox()

  private final class StatusBox: @unchecked Sendable {
    var status: Pan115CredentialStatus = .unknown
  }

  /// 当前 115 凭证在线状态。
  public var credentialStatus: Pan115CredentialStatus {
    statusLock.lock()
    defer { statusLock.unlock() }
    return statusBox.status
  }

  public init(
    keychainStore: Pan115KeychainStore,
    settingsStore: OmniHubSettingsStore = OmniHubSettingsStore(),
    dian115Client: Dian115Client? = nil,
    configuration: URLSessionConfiguration? = nil,
    offlineThrottleDelay: Duration = Pan115Client.defaultOfflineThrottleDelay,
    sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
  ) {
    self.keychainStore = keychainStore
    self.settingsStore = settingsStore
    self.dian115Client =
      dian115Client
      ?? Dian115Client(settings: settingsStore, configuration: configuration)
    self.transport = OmniHubHTTPTransport(
      requestTimeout: 20,
      resourceTimeout: 30,
      configuration: configuration
    )
    self.offlineThrottleDelay = offlineThrottleDelay
    self.sleep = sleep
  }

  /// 凭证探针：`GET https://aps.115.com/natsort/files.php?...`。
  @discardableResult
  public func checkCredentialStatus(cookieOverride: String? = nil) async throws
    -> Pan115CredentialStatus
  {
    let rawCookie =
      (cookieOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
      ? cookieOverride!.trimmingCharacters(in: .whitespacesAndNewlines)
      : keychainStore.readCookie()

    guard let cookie = rawCookie, !cookie.isEmpty else {
      updateCredentialStatus(.offline)
      return .offline
    }

    guard let url = URL(string: Self.probeURLString) else {
      updateCredentialStatus(.offline)
      return .offline
    }
    var request = URLRequest(url: url)
    request.httpMethod = "GET"
    request.setValue(cookie, forHTTPHeaderField: "Cookie")
    request.setValue("application/json", forHTTPHeaderField: "Accept")

    let (data, http): (Data, HTTPURLResponse)
    do {
      (data, http) = try await transport.execute(request)
    } catch let urlError as URLError {
      throw Pan115Error.networkError(
        code: urlError.errorCode, message: urlError.localizedDescription)
    } catch {
      throw Pan115Error.networkError(code: -1, message: error.localizedDescription)
    }

    if http.statusCode == 401 || http.statusCode == 403 {
      updateCredentialStatus(.offline)
      return .offline
    }
    guard (200..<300).contains(http.statusCode) else {
      let msg = String(data: data, encoding: .utf8) ?? ""
      throw Pan115Error.httpError(statusCode: http.statusCode, message: msg)
    }

    let rawText = String(data: data, encoding: .utf8) ?? ""
    if let probe = try? JSONDecoder().decode(RawProbeResponse.self, from: data) {
      if probe.state == true {
        updateCredentialStatus(.online)
        return .online
      }
      if probe.errno == 99 || rawText.contains("请先登录") || rawText.contains("请重新登录") {
        updateCredentialStatus(.offline)
        return .offline
      }
      updateCredentialStatus(.offline)
      return .offline
    }

    if rawText.contains("请先登录") || rawText.contains("请重新登录") {
      updateCredentialStatus(.offline)
      return .offline
    }
    throw Pan115Error.invalidJSON("无法解析 115 探针响应")
  }

  /// 统一转存入口：优先走 `/api/pan115/transfer` 网关代理，凭证失效立即停机标离线，其余异常自动回落 115 客户端直连。
  public func transfer(
    mediaType: String,
    cidOverride: String? = nil,
    shareItem: Dian115ShareItem? = nil,
    shareUrl: String? = nil,
    receiveCode: String? = nil,
    magnetUrl: String? = nil,
    magnetUrls: [String] = [],
    cookieOverride: String? = nil
  ) async throws -> Pan115TransferResult {
    let resolvedCookie =
      (cookieOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
      ? cookieOverride!.trimmingCharacters(in: .whitespacesAndNewlines)
      : keychainStore.readCookie()

    guard let cookie = resolvedCookie, !cookie.isEmpty else {
      updateCredentialStatus(.offline)
      throw Pan115Error.missingCookie
    }

    let targetCid =
      (cidOverride?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
      ? cidOverride!.trimmingCharacters(in: .whitespacesAndNewlines)
      : Pan115MediaTypeHelper.targetCid(
        mediaType: mediaType,
        shareItem: shareItem,
        movieCid: settingsStore.movieCid,
        tvCid: settingsStore.tvCid
      )

    let cleanShareUrl = shareUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let cleanReceiveCode = receiveCode?.trimmingCharacters(in: .whitespacesAndNewlines)
    let hasOfflineInput =
      (magnetUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
      || !magnetUrls.isEmpty
    let offlineReport: OfflineUrlCollectionResult? =
      hasOfflineInput
      ? OfflineUrlValidator.collectOfflineUrls(magnetUrl: magnetUrl, magnetUrls: magnetUrls)
      : nil

    if cleanShareUrl.isEmpty {
      if let offlineReport {
        if offlineReport.validUrls.isEmpty {
          throw Pan115Error.invalidOfflineUrls(offlineReport)
        }
      } else {
        throw Pan115Error.invalidOfflineUrls(OfflineUrlCollectionResult())
      }
    }

    let gatewayPayload = Pan115TransferRequest(
      mediaType: mediaType,
      cid: targetCid,
      cookie: cookie,
      shareUrl: cleanShareUrl.isEmpty ? nil : cleanShareUrl,
      receiveCode: (cleanReceiveCode?.isEmpty == false) ? cleanReceiveCode : nil,
      magnetUrl: offlineReport?.validUrls.first,
      magnetUrls: (offlineReport?.validUrls.count ?? 0) > 1 ? offlineReport?.validUrls : nil
    )

    do {
      let gatewayResp = try await dian115Client.transferToPan115(gatewayPayload)
      if gatewayResp.isSuccess {
        updateCredentialStatus(.online)
        return Pan115TransferResult(
          success: true,
          usedDirectFallback: false,
          credentialInvalidated: false,
          errno: gatewayResp.errno,
          errcode: gatewayResp.errcode,
          message: gatewayResp.resolvedErrorMessage ?? "转存成功",
          addedCount: max(1, offlineReport?.validUrls.count ?? 1),
          alreadyExistsCount: 0,
          offlineCollectionReport: offlineReport
        )
      }

      let message = gatewayResp.resolvedErrorMessage ?? "网关转存失败"
      let effectiveErrno = gatewayResp.errno ?? gatewayResp.errcode
      if Self.isGatewayCredentialInvalid(errno: effectiveErrno, message: message) {
        updateCredentialStatus(.offline)
        throw Pan115Error.credentialOffline(errno: effectiveErrno, message: message)
      }
      // 非凭证失效的网关业务异常 -> 自动回落 115 直连。
    } catch let error as Pan115Error {
      throw error
    } catch let error as Dian115Error {
      if case .httpError(_, let body) = error {
        if let decoded = try? JSONDecoder().decode(
          Pan115TransferResponse.self, from: Data(body.utf8))
        {
          let effectiveErrno = decoded.errno ?? decoded.errcode
          let message = decoded.resolvedErrorMessage ?? body
          if Self.isGatewayCredentialInvalid(errno: effectiveErrno, message: message) {
            updateCredentialStatus(.offline)
            throw Pan115Error.credentialOffline(errno: effectiveErrno, message: message)
          }
        } else if Self.isGatewayCredentialInvalid(errno: nil, message: body) {
          updateCredentialStatus(.offline)
          throw Pan115Error.credentialOffline(errno: nil, message: body)
        }
      }
      // 其余网关网络/HTTP异常 -> 自动回落 115 直连。
    } catch {
      // 自动回落 115 直连。
    }

    if !cleanShareUrl.isEmpty {
      return try await saveShareDirect(
        shareUrl: cleanShareUrl,
        receiveCode: cleanReceiveCode,
        cid: targetCid,
        cookie: cookie
      )
    }

    let urlsToSubmit = offlineReport?.validUrls ?? []
    return try await addOfflineDirect(
      urls: urlsToSubmit,
      cid: targetCid,
      cookie: cookie,
      precomputedReport: offlineReport
    )
  }

  /// 115 客户端直连离线下载：`POST https://115.com/web/lixian/?ct=lixian&ac=add_task_url`。
  public func addOfflineDirect(
    urls: [String],
    cid: String,
    cookie: String,
    precomputedReport: OfflineUrlCollectionResult? = nil
  ) async throws -> Pan115TransferResult {
    let report = precomputedReport ?? OfflineUrlValidator.collectOfflineUrls(magnetUrls: urls)
    guard !report.validUrls.isEmpty else {
      throw Pan115Error.invalidOfflineUrls(report)
    }
    guard let endpointURL = URL(string: Self.directOfflineURLString) else {
      throw Pan115Error.invalidShareURL(Self.directOfflineURLString)
    }

    var addedCount = 0
    var alreadyExistsCount = 0
    var lastErrorMessage: String?

    for (index, link) in report.validUrls.enumerated() {
      if index > 0 {
        try await sleep(offlineThrottleDelay)
      }

      var request = URLRequest(url: endpointURL)
      request.httpMethod = "POST"
      request.setValue(cookie, forHTTPHeaderField: "Cookie")
      request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
      request.setValue("application/json", forHTTPHeaderField: "Accept")
      request.httpBody = OmniHubHTTPTransport.formURLEncodedData([
        ("url", link),
        ("wp_path_id", cid),
      ])

      let (data, http) = try await executeDirect(request)
      guard (200..<300).contains(http.statusCode) else {
        let msg = String(data: data, encoding: .utf8) ?? ""
        throw Pan115Error.httpError(statusCode: http.statusCode, message: msg)
      }

      let rawResp: RawDirect115Response
      do {
        rawResp = try JSONDecoder().decode(RawDirect115Response.self, from: data)
      } catch {
        throw Pan115Error.invalidJSON(error.localizedDescription)
      }

      if let errno = rawResp.errno, Self.directInvalidCredentialErrnos.contains(errno) {
        updateCredentialStatus(.offline)
        throw Pan115Error.credentialOffline(
          errno: errno,
          message: rawResp.errorMsg ?? "115 登录凭证已失效，请重新登录"
        )
      }

      if rawResp.state == true {
        addedCount += 1
      } else if rawResp.errcode == 10008 {
        alreadyExistsCount += 1
      } else {
        lastErrorMessage = rawResp.errorMsg ?? "离线任务添加失败"
      }
    }

    let totalSuccess = addedCount + alreadyExistsCount
    if totalSuccess > 0 {
      updateCredentialStatus(.online)
    }
    return Pan115TransferResult(
      success: totalSuccess > 0,
      usedDirectFallback: true,
      credentialInvalidated: false,
      message: totalSuccess > 0
        ? "离线转存成功（新增 \(addedCount)，已存在 \(alreadyExistsCount)）"
        : (lastErrorMessage ?? "离线任务添加失败"),
      addedCount: addedCount,
      alreadyExistsCount: alreadyExistsCount,
      offlineCollectionReport: report
    )
  }

  /// 115 客户端直连分享转存：`GET /share/snap` 提取文件 ID 后 `POST /share/receive`。
  public func saveShareDirect(
    shareUrl: String,
    receiveCode: String? = nil,
    cid: String,
    cookie: String
  ) async throws -> Pan115TransferResult {
    guard let parsed = OfflineUrlValidator.extractShareCode(from: shareUrl) else {
      throw Pan115Error.invalidShareURL(shareUrl)
    }
    let effectiveReceiveCode =
      (receiveCode?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)
      ? receiveCode!.trimmingCharacters(in: .whitespacesAndNewlines)
      : parsed.receiveCode

    // 1. 先请求 share/snap 获取 data.list 中的 file_id / fid / cid 列表。
    guard var snapComponents = URLComponents(string: Self.directShareSnapURLString) else {
      throw Pan115Error.invalidShareURL(Self.directShareSnapURLString)
    }
    var snapQuery = [URLQueryItem(name: "share_code", value: parsed.shareCode)]
    if !effectiveReceiveCode.isEmpty {
      snapQuery.append(URLQueryItem(name: "receive_code", value: effectiveReceiveCode))
    }
    snapComponents.queryItems = snapQuery
    guard let snapURL = snapComponents.url else {
      throw Pan115Error.invalidShareURL(Self.directShareSnapURLString)
    }

    var snapRequest = URLRequest(url: snapURL)
    snapRequest.httpMethod = "GET"
    snapRequest.setValue(cookie, forHTTPHeaderField: "Cookie")
    snapRequest.setValue("application/json", forHTTPHeaderField: "Accept")

    let (snapData, snapHttp) = try await executeDirect(snapRequest)
    guard (200..<300).contains(snapHttp.statusCode) else {
      let msg = String(data: snapData, encoding: .utf8) ?? ""
      throw Pan115Error.httpError(statusCode: snapHttp.statusCode, message: msg)
    }

    let snapResp: RawDirectShareSnapResponse
    do {
      snapResp = try JSONDecoder().decode(RawDirectShareSnapResponse.self, from: snapData)
    } catch {
      throw Pan115Error.invalidJSON(error.localizedDescription)
    }

    if let errno = snapResp.errno, Self.directInvalidCredentialErrnos.contains(errno) {
      updateCredentialStatus(.offline)
      throw Pan115Error.credentialOffline(
        errno: errno,
        message: snapResp.error ?? "115 登录凭证已失效，请重新登录"
      )
    }

    guard snapResp.state == true else {
      return Pan115TransferResult(
        success: false,
        usedDirectFallback: true,
        errno: snapResp.errno,
        message: snapResp.error ?? "获取分享文件列表失败"
      )
    }

    let fileIds = (snapResp.data?.list ?? []).compactMap(\.resolvedId)
    let joinedFileIds = fileIds.joined(separator: ",")
    guard !joinedFileIds.isEmpty else {
      return Pan115TransferResult(
        success: false,
        usedDirectFallback: true,
        message: "分享内无可转存文件"
      )
    }

    // 2. 提交 share/receive（必须附带 Referer: https://115.com/s/{shareCode}?password={code}）。
    guard let receiveURL = URL(string: Self.directShareReceiveURLString) else {
      throw Pan115Error.invalidShareURL(Self.directShareReceiveURLString)
    }
    var receiveRequest = URLRequest(url: receiveURL)
    receiveRequest.httpMethod = "POST"
    receiveRequest.setValue(cookie, forHTTPHeaderField: "Cookie")
    receiveRequest.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    receiveRequest.setValue("application/json", forHTTPHeaderField: "Accept")
    receiveRequest.setValue(
      "https://115.com/s/\(parsed.shareCode)?password=\(effectiveReceiveCode)",
      forHTTPHeaderField: "Referer"
    )
    receiveRequest.httpBody = OmniHubHTTPTransport.formURLEncodedData([
      ("share_code", parsed.shareCode),
      ("receive_code", effectiveReceiveCode),
      ("file_id", joinedFileIds),
      ("cid", cid),
    ])

    let (receiveData, receiveHttp) = try await executeDirect(receiveRequest)
    guard (200..<300).contains(receiveHttp.statusCode) else {
      let msg = String(data: receiveData, encoding: .utf8) ?? ""
      throw Pan115Error.httpError(statusCode: receiveHttp.statusCode, message: msg)
    }

    let receiveResp: RawDirect115Response
    do {
      receiveResp = try JSONDecoder().decode(RawDirect115Response.self, from: receiveData)
    } catch {
      throw Pan115Error.invalidJSON(error.localizedDescription)
    }

    if let errno = receiveResp.errno, Self.directInvalidCredentialErrnos.contains(errno) {
      updateCredentialStatus(.offline)
      throw Pan115Error.credentialOffline(
        errno: errno,
        message: receiveResp.errorMsg ?? "115 登录凭证已失效，请重新登录"
      )
    }

    if receiveResp.state == true {
      updateCredentialStatus(.online)
      return Pan115TransferResult(
        success: true,
        usedDirectFallback: true,
        message: "分享转存成功",
        addedCount: fileIds.count
      )
    }

    return Pan115TransferResult(
      success: false,
      usedDirectFallback: true,
      errno: receiveResp.errno,
      errcode: receiveResp.errcode,
      message: receiveResp.errorMsg ?? "分享转存失败"
    )
  }

  // MARK: - 私有辅助

  private func updateCredentialStatus(_ newStatus: Pan115CredentialStatus) {
    statusLock.lock()
    statusBox.status = newStatus
    statusLock.unlock()
  }

  private func executeDirect(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
    do {
      return try await transport.execute(request)
    } catch let urlError as URLError {
      throw Pan115Error.networkError(
        code: urlError.errorCode, message: urlError.localizedDescription)
    } catch {
      throw Pan115Error.networkError(code: -1, message: error.localizedDescription)
    }
  }

  private static func isGatewayCredentialInvalid(errno: Int?, message: String) -> Bool {
    if let errno, invalidCredentialErrnos.contains(errno) {
      return true
    }
    return invalidCredentialKeywords.contains { message.contains($0) }
  }
}

// MARK: - 115 直连响应解码模型

private struct RawProbeResponse: Decodable {
  let state: Bool?
  let errno: Int?

  private enum CodingKeys: String, CodingKey {
    case state
    case errno
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    state = try container.decodeFlexibleBoolIfPresent(forKey: .state)
    errno = try container.decodeFlexibleIntIfPresent(forKey: .errno)
  }
}

private struct RawDirect115Response: Decodable {
  let state: Bool?
  let errno: Int?
  let errcode: Int?
  let errorMsg: String?

  private enum CodingKeys: String, CodingKey {
    case state
    case errno
    case errcode
    case errorMsg = "error_msg"
    case error
    case message
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    state = try container.decodeFlexibleBoolIfPresent(forKey: .state)
    errno = try container.decodeFlexibleIntIfPresent(forKey: .errno)
    errcode = try container.decodeFlexibleIntIfPresent(forKey: .errcode)
    let m1 = try container.decodeIfPresent(String.self, forKey: .errorMsg)
    let m2 = try container.decodeIfPresent(String.self, forKey: .error)
    let m3 = try container.decodeIfPresent(String.self, forKey: .message)
    errorMsg =
      [m1, m2, m3].first(where: {
        ($0?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty) == false
      }) ?? nil
  }
}

private struct RawDirectShareSnapResponse: Decodable {
  let state: Bool?
  let errno: Int?
  let error: String?
  let data: RawDirectShareSnapData?

  private enum CodingKeys: String, CodingKey {
    case state
    case errno
    case error
    case data
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    state = try container.decodeFlexibleBoolIfPresent(forKey: .state)
    errno = try container.decodeFlexibleIntIfPresent(forKey: .errno)
    error = try container.decodeIfPresent(String.self, forKey: .error)
    data = try container.decodeIfPresent(RawDirectShareSnapData.self, forKey: .data)
  }
}

private struct RawDirectShareSnapData: Decodable {
  let list: [RawDirectShareFileItem]?
}

private struct RawDirectShareFileItem: Decodable {
  let fileId: String?
  let fid: String?
  let cid: String?

  var resolvedId: String? {
    for candidate in [fileId, fid, cid] {
      if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
      {
        return trimmed
      }
    }
    return nil
  }

  private enum CodingKeys: String, CodingKey {
    case fileId = "file_id"
    case fid
    case cid
  }

  init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    fileId = try container.decodeFlexibleStringIfPresent(forKey: .fileId)
    fid = try container.decodeFlexibleStringIfPresent(forKey: .fid)
    cid = try container.decodeFlexibleStringIfPresent(forKey: .cid)
  }
}
