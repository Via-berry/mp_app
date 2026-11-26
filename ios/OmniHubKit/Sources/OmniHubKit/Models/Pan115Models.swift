import Foundation

/// 115 默认目标目录 ID 常量。
public enum Pan115Defaults {
  public static let movieCid = "3374319270869599334"
  public static let tvCid = "3374342216908539463"
}

/// 115 凭证在线状态。
public enum Pan115CredentialStatus: String, Sendable, Equatable {
  case unknown
  case online
  case offline
}

/// 115 扫码登录支持的 4 种设备身份及精确请求参数。
public enum Pan115DeviceType: String, CaseIterable, Codable, Sendable {
  case web
  case android
  case ios
  case tv

  /// 路径段 `{channel}`。
  public var channel: String {
    switch self {
    case .web: return "web"
    case .android: return "android"
    case .ios: return "ios"
    case .tv: return "tv"
    }
  }

  /// 路径段 `{channelVer}`。
  public var channelVer: String {
    switch self {
    case .web, .tv: return "1.0"
    case .android, .ios: return "5.0.1"
    }
  }

  /// 表单字段 `device`。
  public var device: String {
    switch self {
    case .web: return "Web Browser"
    case .android: return "Android"
    case .ios: return "iPhone"
    case .tv: return "TV"
    }
  }

  /// 表单字段 `os`。
  public var os: String {
    switch self {
    case .web, .tv: return "10.0"
    case .android: return "android"
    case .ios: return "17.0"
    }
  }

  /// 表单字段 `version`。
  public var version: String {
    switch self {
    case .web, .tv: return "1.0"
    case .android, .ios: return "8.0.20.0"
    }
  }

  /// 表单字段 `app`。
  public var app: String {
    switch self {
    case .web: return "web"
    case .android: return "android"
    case .ios: return "ios"
    case .tv: return "tv"
    }
  }
}

/// 115 扫码令牌（官方有效期 120 秒，最多自动刷新 3 次）。
public struct One115QrToken: Codable, Sendable, Equatable {
  public static let officialTTLSeconds: TimeInterval = 120
  public static let maxAutoRefreshCount: Int = 3

  public let uid: String
  public let time: Int64
  public let sign: String
  public let fetchedAt: Date

  /// 本地生成二维码所使用的授权链接。
  public var qrContentUrl: String {
    "https://115.com/scan/dg-\(uid)"
  }

  public init(uid: String, time: Int64, sign: String, fetchedAt: Date = Date()) {
    self.uid = uid
    self.time = time
    self.sign = sign
    self.fetchedAt = fetchedAt
  }

  /// 判断令牌是否已超过 120 秒官方有效期。
  public func isExpired(now: Date = Date()) -> Bool {
    now.timeIntervalSince(fetchedAt) >= Self.officialTTLSeconds
  }
}

/// 115 扫码轮询状态。
public enum One115QrStatus: Sendable, Equatable {
  case waiting
  case scanned
  case confirmed
  case expired
}

/// 115 扫码登录成功换取的凭证结果。
public struct One115QrLoginResult: Sendable, Equatable {
  public let cookieString: String
  public let uid: String
  public let cid: String
  public let seid: String

  public init(cookieString: String, uid: String, cid: String, seid: String) {
    self.cookieString = cookieString
    self.uid = uid
    self.cid = cid
    self.seid = seid
  }
}

/// 网关转存代理请求（`POST /api/pan115/transfer`）。
public struct Pan115TransferRequest: Codable, Sendable, Equatable {
  public let mediaType: String
  public let cid: String
  public let cookie: String
  public let shareUrl: String?
  public let receiveCode: String?
  public let magnetUrl: String?
  public let magnetUrls: [String]?

  public init(
    mediaType: String,
    cid: String,
    cookie: String,
    shareUrl: String? = nil,
    receiveCode: String? = nil,
    magnetUrl: String? = nil,
    magnetUrls: [String]? = nil
  ) {
    self.mediaType = mediaType
    self.cid = cid
    self.cookie = cookie
    self.shareUrl = shareUrl
    self.receiveCode = receiveCode
    self.magnetUrl = magnetUrl
    self.magnetUrls = magnetUrls
  }

  private enum CodingKeys: String, CodingKey {
    case mediaType = "media_type"
    case cid
    case cookie
    case shareUrl = "share_url"
    case receiveCode = "receive_code"
    case magnetUrl = "magnet_url"
    case magnetUrls = "magnet_urls"
  }
}

/// 网关转存代理响应（`POST /api/pan115/transfer`）。
public struct Pan115TransferResponse: Codable, Sendable, Equatable {
  public let state: Bool?
  public let success: Bool?
  public let errno: Int?
  public let errcode: Int?
  public let error: String?
  public let message: String?
  public let detail: String?

  public var isSuccess: Bool {
    state == true || success == true
  }

  /// 提取可读错误描述。
  public var resolvedErrorMessage: String? {
    for candidate in [error, message, detail] {
      if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
      {
        return trimmed
      }
    }
    return nil
  }

  public init(
    state: Bool? = nil,
    success: Bool? = nil,
    errno: Int? = nil,
    errcode: Int? = nil,
    error: String? = nil,
    message: String? = nil,
    detail: String? = nil
  ) {
    self.state = state
    self.success = success
    self.errno = errno
    self.errcode = errcode
    self.error = error
    self.message = message
    self.detail = detail
  }

  private enum CodingKeys: String, CodingKey {
    case state
    case success
    case errno
    case errcode
    case error
    case message
    case detail
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    state = try container.decodeFlexibleBoolIfPresent(forKey: .state)
    success = try container.decodeFlexibleBoolIfPresent(forKey: .success)
    errno = try container.decodeFlexibleIntIfPresent(forKey: .errno)
    errcode = try container.decodeFlexibleIntIfPresent(forKey: .errcode)
    error = try container.decodeIfPresent(String.self, forKey: .error)
    message = try container.decodeIfPresent(String.self, forKey: .message)
    detail = try container.decodeIfPresent(String.self, forKey: .detail)
  }
}

/// 115 转存执行结果（含网关与直连兜底、拦截统计）。
public struct Pan115TransferResult: Sendable, Equatable {
  public let success: Bool
  public let usedDirectFallback: Bool
  public let credentialInvalidated: Bool
  public let errno: Int?
  public let errcode: Int?
  public let message: String
  public let addedCount: Int
  public let alreadyExistsCount: Int
  public let offlineCollectionReport: OfflineUrlCollectionResult?

  public init(
    success: Bool,
    usedDirectFallback: Bool = false,
    credentialInvalidated: Bool = false,
    errno: Int? = nil,
    errcode: Int? = nil,
    message: String,
    addedCount: Int = 0,
    alreadyExistsCount: Int = 0,
    offlineCollectionReport: OfflineUrlCollectionResult? = nil
  ) {
    self.success = success
    self.usedDirectFallback = usedDirectFallback
    self.credentialInvalidated = credentialInvalidated
    self.errno = errno
    self.errcode = errcode
    self.message = message
    self.addedCount = addedCount
    self.alreadyExistsCount = alreadyExistsCount
    self.offlineCollectionReport = offlineCollectionReport
  }
}

/// 媒体类型与目标目录智能路由辅助。
public enum Pan115MediaTypeHelper {
  /// 判定资源是否归类为电影（true 走 `movieCid`，false 走 `tvCid`）。
  public static func isMovieType(
    mediaType: String?,
    shareItem: Dian115ShareItem? = nil
  ) -> Bool {
    if let shareItem {
      if (shareItem.season ?? 0) > 0 {
        return false
      }
      if let seasons = shareItem.seasons?.trimmingCharacters(in: .whitespacesAndNewlines),
        !seasons.isEmpty, seasons != "0"
      {
        return false
      }
      if (shareItem.episodeCount ?? 0) > 0 {
        return false
      }
    }

    let lower = mediaType?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    if lower.contains("tv") || lower.contains("剧") || lower.contains("show")
      || lower.contains("series") || lower.contains("anime")
    {
      return false
    }
    if lower.contains("movie") || lower.contains("电影") {
      return true
    }
    return true
  }

  /// 根据媒体类型和分享条目返回目标 115 目录 CID。
  public static func targetCid(
    mediaType: String?,
    shareItem: Dian115ShareItem? = nil,
    movieCid: String = Pan115Defaults.movieCid,
    tvCid: String = Pan115Defaults.tvCid
  ) -> String {
    isMovieType(mediaType: mediaType, shareItem: shareItem) ? movieCid : tvCid
  }
}
