import Foundation

/// 通用 JSON 兼容值，用于安全承载后端返回的可变结构字段（如 `proxy`、`user_data`）。
public enum OmniJSONValue: Codable, Sendable, Equatable {
  case string(String)
  case int(Int64)
  case double(Double)
  case bool(Bool)
  case object([String: OmniJSONValue])
  case array([OmniJSONValue])
  case null

  /// 从任意 JSON 节点解码为兼容值。
  public init(from decoder: any Decoder) throws {
    let container = try decoder.singleValueContainer()
    if container.decodeNil() {
      self = .null
    } else if let value = try? container.decode(Bool.self) {
      self = .bool(value)
    } else if let value = try? container.decode(Int64.self) {
      self = .int(value)
    } else if let value = try? container.decode(Double.self) {
      self = .double(value)
    } else if let value = try? container.decode(String.self) {
      self = .string(value)
    } else if let value = try? container.decode([String: OmniJSONValue].self) {
      self = .object(value)
    } else if let value = try? container.decode([OmniJSONValue].self) {
      self = .array(value)
    } else {
      throw DecodingError.dataCorruptedError(
        in: container, debugDescription: "无法识别的 JSON 值类型")
    }
  }

  /// 将兼容值编码回原始 JSON 表示。
  public func encode(to encoder: any Encoder) throws {
    var container = encoder.singleValueContainer()
    switch self {
    case .string(let value): try container.encode(value)
    case .int(let value): try container.encode(value)
    case .double(let value): try container.encode(value)
    case .bool(let value): try container.encode(value)
    case .object(let value): try container.encode(value)
    case .array(let value): try container.encode(value)
    case .null: try container.encodeNil()
    }
  }
}

/// 癫影网关 `/health` 健康检查响应。
public struct Dian115HealthResponse: Codable, Sendable, Equatable {
  public let status: String
  public let initialized: Bool?

  /// 判定服务是否处于健康且已初始化状态。
  public var isHealthy: Bool {
    status.lowercased() == "healthy" && (initialized ?? true)
  }

  public init(status: String, initialized: Bool? = nil) {
    self.status = status
    self.initialized = initialized
  }

  private enum CodingKeys: String, CodingKey {
    case status
    case initialized
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    status = try container.decodeIfPresent(String.self, forKey: .status) ?? ""
    initialized = try container.decodeFlexibleBoolIfPresent(forKey: .initialized)
  }
}

/// 癫影账号信息明细（位于 `/api/status` 的 `account` 字段）。
public struct Dian115AccountInfo: Codable, Sendable, Equatable {
  public let nickname: String?
  public let points: Int?
  public let vip: Bool?
  public let lastSigninDate: String?
  public let consecutiveSignin: Int?

  public init(
    nickname: String? = nil,
    points: Int? = nil,
    vip: Bool? = nil,
    lastSigninDate: String? = nil,
    consecutiveSignin: Int? = nil
  ) {
    self.nickname = nickname
    self.points = points
    self.vip = vip
    self.lastSigninDate = lastSigninDate
    self.consecutiveSignin = consecutiveSignin
  }

  private enum CodingKeys: String, CodingKey {
    case nickname
    case points
    case vip
    case lastSigninDate = "last_signin_date"
    case consecutiveSignin = "consecutive_signin"
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    nickname = try container.decodeIfPresent(String.self, forKey: .nickname)
    points = try container.decodeFlexibleIntIfPresent(forKey: .points)
    vip = try container.decodeFlexibleBoolIfPresent(forKey: .vip)
    lastSigninDate = try container.decodeIfPresent(String.self, forKey: .lastSigninDate)
    consecutiveSignin = try container.decodeFlexibleIntIfPresent(forKey: .consecutiveSignin)
  }
}

/// 癫影网关 `/api/status` 状态与积分响应。
public struct Dian115StatusResponse: Codable, Sendable, Equatable {
  public let service: String
  public let isAuthenticated: Bool
  public let points: Int
  public let isVip: Bool
  public let account: Dian115AccountInfo?
  public let proxy: OmniJSONValue?

  /// 网络不可达或服务未就绪时的离线兜底状态。
  public static let offlineFallback = Dian115StatusResponse(
    service: "offline",
    isAuthenticated: false,
    points: 0,
    isVip: false,
    account: nil,
    proxy: nil
  )

  public init(
    service: String = "dian115",
    isAuthenticated: Bool,
    points: Int,
    isVip: Bool,
    account: Dian115AccountInfo? = nil,
    proxy: OmniJSONValue? = nil
  ) {
    self.service = service
    self.isAuthenticated = isAuthenticated
    self.points = points
    self.isVip = isVip
    self.account = account
    self.proxy = proxy
  }

  /// 按指定日期的 `yyyy-MM-dd` 前缀判断今日是否已完成签到。
  public func isTodaySigned(now: Date = Date(), timeZone: TimeZone = .current) -> Bool {
    guard let lastDate = account?.lastSigninDate?.trimmingCharacters(in: .whitespacesAndNewlines),
      !lastDate.isEmpty
    else { return false }
    let formatter = DateFormatter()
    formatter.calendar = Calendar(identifier: .gregorian)
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = timeZone
    formatter.dateFormat = "yyyy-MM-dd"
    let todayPrefix = formatter.string(from: now)
    return lastDate.hasPrefix(todayPrefix)
  }

  private enum CodingKeys: String, CodingKey {
    case service
    case isAuthenticated = "is_authenticated"
    case points
    case isVip = "is_vip"
    case account
    case proxy
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    let rawService = try container.decodeIfPresent(String.self, forKey: .service)
    service = (rawService?.isEmpty == false) ? rawService! : "dian115"
    isAuthenticated = try container.decodeFlexibleBoolIfPresent(forKey: .isAuthenticated) ?? false
    let decodedAccount = try container.decodeIfPresent(Dian115AccountInfo.self, forKey: .account)
    account = decodedAccount
    points =
      try container.decodeFlexibleIntIfPresent(forKey: .points)
      ?? decodedAccount?.points
      ?? 0
    isVip =
      try container.decodeFlexibleBoolIfPresent(forKey: .isVip)
      ?? decodedAccount?.vip
      ?? false
    proxy = try container.decodeIfPresent(OmniJSONValue.self, forKey: .proxy)
  }
}

/// 癫影影视检索单条结果（`/api/search`）。
public struct Dian115SearchResult: Codable, Sendable, Equatable, Identifiable {
  public var id: Int { tmdbId }
  public let tmdbId: Int
  public let title: String
  public let originalTitle: String?
  public let year: String?
  public let mediaType: String
  public let posterUrl: String?
  public let backdropUrl: String?
  public let voteAverage: Double?
  public let overview: String?

  public init(
    tmdbId: Int,
    title: String,
    originalTitle: String? = nil,
    year: String? = nil,
    mediaType: String,
    posterUrl: String? = nil,
    backdropUrl: String? = nil,
    voteAverage: Double? = nil,
    overview: String? = nil
  ) {
    self.tmdbId = tmdbId
    self.title = title
    self.originalTitle = originalTitle
    self.year = year
    self.mediaType = mediaType
    self.posterUrl = posterUrl
    self.backdropUrl = backdropUrl
    self.voteAverage = voteAverage
    self.overview = overview
  }

  private enum CodingKeys: String, CodingKey {
    case tmdbId = "tmdb_id"
    case title
    case originalTitle = "original_title"
    case year
    case mediaType = "media_type"
    case posterUrl = "poster_url"
    case backdropUrl = "backdrop_url"
    case voteAverage = "vote_average"
    case overview
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    tmdbId = try container.decodeFlexibleIntIfPresent(forKey: .tmdbId) ?? 0
    title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
    originalTitle = try container.decodeIfPresent(String.self, forKey: .originalTitle)
    year = try container.decodeFlexibleStringIfPresent(forKey: .year)
    mediaType = try container.decodeIfPresent(String.self, forKey: .mediaType) ?? "movie"
    posterUrl = try container.decodeIfPresent(String.self, forKey: .posterUrl)
    backdropUrl = try container.decodeIfPresent(String.self, forKey: .backdropUrl)
    voteAverage = try container.decodeFlexibleDoubleIfPresent(forKey: .voteAverage)
    overview = try container.decodeIfPresent(String.self, forKey: .overview)
  }
}

/// 癫影影视检索响应（`/api/search`）。
public struct Dian115SearchResponse: Codable, Sendable, Equatable {
  public let query: String
  public let page: Int
  public let totalResults: Int
  public let results: [Dian115SearchResult]

  public init(query: String, page: Int, totalResults: Int, results: [Dian115SearchResult]) {
    self.query = query
    self.page = page
    self.totalResults = totalResults
    self.results = results
  }

  private enum CodingKeys: String, CodingKey {
    case query
    case page
    case totalResults = "total_results"
    case results
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    query = try container.decodeIfPresent(String.self, forKey: .query) ?? ""
    page = try container.decodeFlexibleIntIfPresent(forKey: .page) ?? 1
    totalResults = try container.decodeFlexibleIntIfPresent(forKey: .totalResults) ?? 0
    results = try container.decodeIfPresent([Dian115SearchResult].self, forKey: .results) ?? []
  }
}

/// 癫影候选分享可用的分季统计项。
public struct Dian115AvailableSeason: Codable, Sendable, Equatable {
  public let season: Int
  public let shareCount: Int

  public init(season: Int, shareCount: Int) {
    self.season = season
    self.shareCount = shareCount
  }

  private enum CodingKeys: String, CodingKey {
    case season
    case shareCount = "share_count"
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    season = try container.decodeFlexibleIntIfPresent(forKey: .season) ?? 0
    shareCount = try container.decodeFlexibleIntIfPresent(forKey: .shareCount) ?? 0
  }
}

/// 癫影候选分享单条资源，完整兼容原网关与 OmniHub 实测字段回退规则。
public struct Dian115ShareItem: Codable, Sendable, Equatable, Identifiable {
  public let id: String
  public let resourceId: String?
  public let shareKind: String
  public let shareKindLabel: String?
  public let season: Int?
  public let seasons: String?
  public let episodeCount: Int?
  public let episodes: String?
  public let resolution: String?
  public let source: String?
  public let videoCodec: String?
  public let audioCodec: String?
  public let hdr: String?
  public let hasChineseSubtitle: Bool
  public let totalSizeHuman: String?
  public let totalSizeBytes: Int64
  public let unlockCost: Int
  public let fileName: String?
  public let fileExtension: String?
  public let fileList: [String]
  public let tagRaw: String?
  public let sharerName: String?
  public let sharerRole: String?
  public let isVipSharer: Bool
  public let createdAt: String?
  public let useCount: Int
  public let isUnlocked: Bool
  public let url115: String?
  public let shareUrl: String?
  public let shareCode: String?
  public let receiveCode: String?
  public let magnetUrl: String?
  public let magnet: String?
  public let url: String?
  public let urls: [String]
  public let magnetUrls: [String]

  /// 是否为 115 分享渠道。
  public var is115: Bool {
    shareKind == "115" || (shareKindLabel?.contains("115") ?? false)
  }

  /// 是否为离线/磁力渠道（同时兼容 `offline`、`magnet` 与中文标签）。
  public var isMagnet: Bool {
    shareKind == "offline" || shareKind == "magnet" || (shareKindLabel?.contains("磁力") ?? false)
  }

  /// 依次回退提取 115 分享链接：`share_url ?? url_115 ?? ""`。
  public var resolvedShareUrl: String {
    if let shareUrl = shareUrl?.trimmingCharacters(in: .whitespacesAndNewlines), !shareUrl.isEmpty {
      return shareUrl
    }
    if let url115 = url115?.trimmingCharacters(in: .whitespacesAndNewlines), !url115.isEmpty {
      return url115
    }
    return ""
  }

  /// 从 `urls ?? magnet_urls`、`url`、`magnet_url ?? magnet`、`tag_raw`（仅当包含 `ed2k://` 或 `magnet:?`）统一抽取离线候选链接。
  public var resolvedOfflineUrls: [String] {
    var collected: [String] = []
    var seen = Set<String>()

    func appendUnique(_ raw: String?) {
      guard let raw else { return }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
      collected.append(trimmed)
    }

    let primaryList = urls.isEmpty ? magnetUrls : urls
    for entry in primaryList {
      appendUnique(entry)
    }
    appendUnique(url)
    appendUnique(magnetUrl ?? magnet)

    if let tagRaw = tagRaw?.trimmingCharacters(in: .whitespacesAndNewlines),
      tagRaw.localizedCaseInsensitiveContains("ed2k://")
        || tagRaw.localizedCaseInsensitiveContains("magnet:?")
    {
      let extracted = Self.extractProtocolLinks(from: tagRaw)
      if extracted.isEmpty {
        appendUnique(tagRaw)
      } else {
        for link in extracted {
          appendUnique(link)
        }
      }
    }

    return collected
  }

  /// 将已解锁状态及链接投影为 `Dian115UnlockResult`，供缓存刷新或回退提取使用。
  public func asUnlockResult() -> Dian115UnlockResult? {
    let resolvedShare = resolvedShareUrl
    let offline = resolvedOfflineUrls
    let primaryMagnet = magnetUrl?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    let effectiveMagnet = !primaryMagnet.isEmpty ? primaryMagnet : (offline.first ?? "")
    guard !resolvedShare.isEmpty || !effectiveMagnet.isEmpty || !offline.isEmpty else {
      return nil
    }
    return Dian115UnlockResult(
      code: "ok",
      message: nil,
      detail: nil,
      shareUrl: resolvedShare,
      shareCode: shareCode ?? "",
      receiveCode: receiveCode ?? "",
      magnetUrl: effectiveMagnet,
      urls: offline,
      pointsCost: unlockCost,
      unlockedAtTimestamp: nil
    )
  }

  public init(
    id: String,
    resourceId: String? = nil,
    shareKind: String = "",
    shareKindLabel: String? = nil,
    season: Int? = nil,
    seasons: String? = nil,
    episodeCount: Int? = nil,
    episodes: String? = nil,
    resolution: String? = nil,
    source: String? = nil,
    videoCodec: String? = nil,
    audioCodec: String? = nil,
    hdr: String? = nil,
    hasChineseSubtitle: Bool = false,
    totalSizeHuman: String? = nil,
    totalSizeBytes: Int64 = 0,
    unlockCost: Int = 0,
    fileName: String? = nil,
    fileExtension: String? = nil,
    fileList: [String] = [],
    tagRaw: String? = nil,
    sharerName: String? = nil,
    sharerRole: String? = nil,
    isVipSharer: Bool = false,
    createdAt: String? = nil,
    useCount: Int = 0,
    isUnlocked: Bool = false,
    url115: String? = nil,
    shareUrl: String? = nil,
    shareCode: String? = nil,
    receiveCode: String? = nil,
    magnetUrl: String? = nil,
    magnet: String? = nil,
    url: String? = nil,
    urls: [String] = [],
    magnetUrls: [String] = []
  ) {
    self.id = id
    self.resourceId = resourceId
    self.shareKind = shareKind
    self.shareKindLabel = shareKindLabel
    self.season = season
    self.seasons = seasons
    self.episodeCount = episodeCount
    self.episodes = episodes
    self.resolution = resolution
    self.source = source
    self.videoCodec = videoCodec
    self.audioCodec = audioCodec
    self.hdr = hdr
    self.hasChineseSubtitle = hasChineseSubtitle
    self.totalSizeHuman = totalSizeHuman
    self.totalSizeBytes = totalSizeBytes
    self.unlockCost = unlockCost
    self.fileName = fileName
    self.fileExtension = fileExtension
    self.fileList = fileList
    self.tagRaw = tagRaw
    self.sharerName = sharerName
    self.sharerRole = sharerRole
    self.isVipSharer = isVipSharer
    self.createdAt = createdAt
    self.useCount = useCount
    self.isUnlocked = isUnlocked
    self.url115 = url115
    self.shareUrl = shareUrl
    self.shareCode = shareCode
    self.receiveCode = receiveCode
    self.magnetUrl = magnetUrl
    self.magnet = magnet
    self.url = url
    self.urls = urls
    self.magnetUrls = magnetUrls
  }

  private enum CodingKeys: String, CodingKey {
    case id
    case resourceId = "resource_id"
    case shareKind = "share_kind"
    case shareKindLabel = "share_kind_label"
    case season
    case seasons
    case episodeCount = "episode_count"
    case episodes
    case resolution
    case source
    case videoCodec = "video_codec"
    case audioCodec = "audio_codec"
    case hdr
    case hasChineseSubtitle = "has_chinese_subtitle"
    case totalSizeHuman = "total_size_human"
    case totalSizeBytes = "total_size_bytes"
    case unlockCost = "unlock_cost"
    case fileName = "file_name"
    case fileExtension = "file_extension"
    case fileList = "file_list"
    case tagRaw = "tag_raw"
    case sharerName = "sharer_name"
    case sharerRole = "sharer_role"
    case isVipSharer = "is_vip_sharer"
    case createdAt = "created_at"
    case useCount = "use_count"
    case isUnlocked = "is_unlocked"
    case url115 = "url_115"
    case shareUrl = "share_url"
    case shareCode = "share_code"
    case receiveCode = "receive_code"
    case magnetUrl = "magnet_url"
    case magnet
    case url
    case urls
    case magnetUrls = "magnet_urls"
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    id = try container.decodeFlexibleStringIfPresent(forKey: .id) ?? ""
    resourceId = try container.decodeFlexibleStringIfPresent(forKey: .resourceId)
    shareKind = try container.decodeIfPresent(String.self, forKey: .shareKind) ?? ""
    shareKindLabel = try container.decodeIfPresent(String.self, forKey: .shareKindLabel)
    season = try container.decodeFlexibleIntIfPresent(forKey: .season)
    seasons = try container.decodeFlexibleStringIfPresent(forKey: .seasons)
    episodeCount = try container.decodeFlexibleIntIfPresent(forKey: .episodeCount)
    episodes = try container.decodeFlexibleStringOrJoinedArray(forKey: .episodes)
    resolution = try container.decodeIfPresent(String.self, forKey: .resolution)
    source = try container.decodeIfPresent(String.self, forKey: .source)
    videoCodec = try container.decodeIfPresent(String.self, forKey: .videoCodec)
    audioCodec = try container.decodeIfPresent(String.self, forKey: .audioCodec)
    hdr = try container.decodeIfPresent(String.self, forKey: .hdr)
    hasChineseSubtitle =
      try container.decodeFlexibleBoolIfPresent(forKey: .hasChineseSubtitle) ?? false
    totalSizeHuman = try container.decodeIfPresent(String.self, forKey: .totalSizeHuman)
    totalSizeBytes = try container.decodeFlexibleInt64IfPresent(forKey: .totalSizeBytes) ?? 0
    unlockCost = try container.decodeFlexibleIntIfPresent(forKey: .unlockCost) ?? 0
    fileName = try container.decodeIfPresent(String.self, forKey: .fileName)
    fileExtension = try container.decodeIfPresent(String.self, forKey: .fileExtension)
    fileList = try container.decodeFlexibleStringList(forKey: .fileList)
    tagRaw = try container.decodeIfPresent(String.self, forKey: .tagRaw)
    sharerName = try container.decodeIfPresent(String.self, forKey: .sharerName)
    sharerRole = try container.decodeIfPresent(String.self, forKey: .sharerRole)
    isVipSharer = try container.decodeFlexibleBoolIfPresent(forKey: .isVipSharer) ?? false
    createdAt = try container.decodeIfPresent(String.self, forKey: .createdAt)
    useCount = try container.decodeFlexibleIntIfPresent(forKey: .useCount) ?? 0
    isUnlocked = try container.decodeFlexibleBoolIfPresent(forKey: .isUnlocked) ?? false
    url115 = try container.decodeIfPresent(String.self, forKey: .url115)
    shareUrl = try container.decodeIfPresent(String.self, forKey: .shareUrl)
    shareCode = try container.decodeIfPresent(String.self, forKey: .shareCode)
    receiveCode = try container.decodeIfPresent(String.self, forKey: .receiveCode)
    magnetUrl = try container.decodeIfPresent(String.self, forKey: .magnetUrl)
    magnet = try container.decodeIfPresent(String.self, forKey: .magnet)
    url = try container.decodeIfPresent(String.self, forKey: .url)
    urls = try container.decodeIfPresent([String].self, forKey: .urls) ?? []
    magnetUrls = try container.decodeIfPresent([String].self, forKey: .magnetUrls) ?? []
  }

  private static func extractProtocolLinks(from text: String) -> [String] {
    guard
      let regex = try? NSRegularExpression(
        pattern: #"(?i)(?:magnet:\?|ed2k://)[^\s]+"#, options: [])
    else { return [] }
    let range = NSRange(text.startIndex..<text.endIndex, in: text)
    return regex.matches(in: text, options: [], range: range).compactMap { match in
      guard let swiftRange = Range(match.range, in: text) else { return nil }
      return String(text[swiftRange])
    }
  }
}

/// 癫影候选分享列表响应（`/api/media/shares`）。
public struct Dian115MediaSharesResponse: Codable, Sendable, Equatable {
  public let availableSeasons: [Dian115AvailableSeason]
  public let sharesCount: Int
  public let totalSharesCount: Int
  public let shares: [Dian115ShareItem]

  public init(
    availableSeasons: [Dian115AvailableSeason],
    sharesCount: Int,
    totalSharesCount: Int,
    shares: [Dian115ShareItem]
  ) {
    self.availableSeasons = availableSeasons
    self.sharesCount = sharesCount
    self.totalSharesCount = totalSharesCount
    self.shares = shares
  }

  private enum CodingKeys: String, CodingKey {
    case availableSeasons = "available_seasons"
    case sharesCount = "shares_count"
    case totalSharesCount = "total_shares_count"
    case shares
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    availableSeasons =
      try container.decodeIfPresent([Dian115AvailableSeason].self, forKey: .availableSeasons) ?? []
    shares = try container.decodeIfPresent([Dian115ShareItem].self, forKey: .shares) ?? []
    sharesCount = try container.decodeFlexibleIntIfPresent(forKey: .sharesCount) ?? shares.count
    totalSharesCount =
      try container.decodeFlexibleIntIfPresent(forKey: .totalSharesCount) ?? sharesCount
  }
}

/// 癫影分享列表分辨率筛选项。
public enum Dian115ResolutionFilter: String, Sendable, CaseIterable {
  case all
  case ultraHD4K = "4K"
  case fullHD1080P = "1080P"
}

/// 癫影分享列表渠道筛选项。
public enum Dian115ChannelFilter: String, Sendable, CaseIterable {
  case all
  case pan115 = "115"
  case offline
}

/// 癫影分享列表排序规则（默认按体积降序）。
public enum Dian115ShareSortOrder: String, Sendable, CaseIterable {
  case sizeDesc = "size_desc"
  case useDesc = "use_desc"
  case dateDesc = "date_desc"
}

/// 癫影候选分享筛选与排序条件。
public struct Dian115ShareFilterOptions: Sendable, Equatable {
  public var resolution: Dian115ResolutionFilter
  public var channel: Dian115ChannelFilter
  public var chineseSubtitleOnly: Bool
  public var season: Int?
  public var sortOrder: Dian115ShareSortOrder

  public init(
    resolution: Dian115ResolutionFilter = .all,
    channel: Dian115ChannelFilter = .all,
    chineseSubtitleOnly: Bool = false,
    season: Int? = nil,
    sortOrder: Dian115ShareSortOrder = .sizeDesc
  ) {
    self.resolution = resolution
    self.channel = channel
    self.chineseSubtitleOnly = chineseSubtitleOnly
    self.season = season
    self.sortOrder = sortOrder
  }

  /// 按规范执行分辨率、渠道、中字、分季过滤与排序。
  public func apply(to shares: [Dian115ShareItem]) -> [Dian115ShareItem] {
    let filtered = shares.filter { item in
      switch resolution {
      case .all:
        break
      case .ultraHD4K:
        let res = item.resolution?.lowercased() ?? ""
        guard res.contains("4k") || res.contains("2160") else { return false }
      case .fullHD1080P:
        let res = item.resolution?.lowercased() ?? ""
        guard res.contains("1080") else { return false }
      }

      switch channel {
      case .all:
        break
      case .pan115:
        guard item.is115 else { return false }
      case .offline:
        guard item.isMagnet else { return false }
      }

      if chineseSubtitleOnly && !item.hasChineseSubtitle {
        return false
      }

      if let season {
        let directMatch = item.season == season
        let tokenMatch: Bool
        if let seasonsText = item.seasons, !seasonsText.isEmpty {
          let tokens = seasonsText.components(separatedBy: CharacterSet(charactersIn: ", -"))
          tokenMatch = tokens.contains { token in
            let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return false }
            return trimmed == "\(season)" || Int(trimmed) == season
          }
        } else {
          tokenMatch = false
        }
        guard directMatch || tokenMatch else { return false }
      }

      return true
    }

    return filtered.sorted { lhs, rhs in
      switch sortOrder {
      case .sizeDesc:
        if lhs.totalSizeBytes != rhs.totalSizeBytes {
          return lhs.totalSizeBytes > rhs.totalSizeBytes
        }
        return lhs.useCount > rhs.useCount
      case .useDesc:
        if lhs.useCount != rhs.useCount {
          return lhs.useCount > rhs.useCount
        }
        return lhs.totalSizeBytes > rhs.totalSizeBytes
      case .dateDesc:
        let leftDate = lhs.createdAt ?? ""
        let rightDate = rhs.createdAt ?? ""
        if leftDate != rightDate {
          return leftDate > rightDate
        }
        return lhs.totalSizeBytes > rhs.totalSizeBytes
      }
    }
  }
}

/// 癫影资源解锁请求体（`POST /api/shares/unlock`）。
public struct Dian115UnlockRequest: Codable, Sendable, Equatable {
  public let shareId: String
  public let resourceId: String?
  public let turnstileToken: String?
  public let tmdbId: Int?
  public let mediaType: String?
  public let season: Int?

  public init(
    shareId: String,
    resourceId: String? = nil,
    turnstileToken: String? = nil,
    tmdbId: Int? = nil,
    mediaType: String? = nil,
    season: Int? = nil
  ) {
    self.shareId = shareId
    self.resourceId = resourceId
    self.turnstileToken = turnstileToken
    self.tmdbId = tmdbId
    self.mediaType = mediaType
    self.season = season
  }

  private enum CodingKeys: String, CodingKey {
    case shareId = "share_id"
    case resourceId = "resource_id"
    case turnstileToken = "turnstile_token"
    case tmdbId = "tmdb_id"
    case mediaType = "media_type"
    case season
  }
}

/// 癫影资源解锁结果，兼容 `receive_code`/`code_pwd`/`password` 等别名字段。
public struct Dian115UnlockResult: Codable, Sendable, Equatable {
  public let code: String
  public let message: String?
  public let detail: String?
  public let shareUrl: String
  public let shareCode: String
  public let receiveCode: String
  public let magnetUrl: String
  public let urls: [String]
  public let pointsCost: Int
  public let unlockedAtTimestamp: Int64?

  /// 是否包含至少一条有效的分享或离线链接。
  public var hasValidLink: Bool {
    !shareUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || !magnetUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
      || urls.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
  }

  /// 是否需要弹出 Cloudflare Turnstile 人机验证。
  public var isTurnstileRequired: Bool {
    code == "turnstile_failed" || code == "turnstile_required"
  }

  /// 兼容 `ok` / `success` / 空串（且带有效链接）的成功判定。
  public var isSuccess: Bool {
    (code == "ok" || code == "success" || code.isEmpty) && hasValidLink
  }

  public init(
    code: String = "ok",
    message: String? = nil,
    detail: String? = nil,
    shareUrl: String = "",
    shareCode: String = "",
    receiveCode: String = "",
    magnetUrl: String = "",
    urls: [String] = [],
    pointsCost: Int = 0,
    unlockedAtTimestamp: Int64? = nil
  ) {
    self.code = code
    self.message = message
    self.detail = detail
    self.shareUrl = shareUrl
    self.shareCode = shareCode
    self.receiveCode = receiveCode
    self.magnetUrl = magnetUrl
    self.urls = urls
    self.pointsCost = pointsCost
    self.unlockedAtTimestamp = unlockedAtTimestamp
  }

  private enum CodingKeys: String, CodingKey {
    case code
    case message
    case detail
    case shareUrl = "share_url"
    case url115 = "url_115"
    case shareCode = "share_code"
    case receiveCode = "receive_code"
    case codePwd = "code_pwd"
    case password
    case magnetUrl = "magnet_url"
    case magnet
    case urls
    case magnetUrls = "magnet_urls"
    case pointsCost = "points_cost"
    case cost
    case unlockedAtTimestamp = "unlocked_at"
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    code = try container.decodeIfPresent(String.self, forKey: .code) ?? ""
    message = try container.decodeIfPresent(String.self, forKey: .message)
    detail = try container.decodeIfPresent(String.self, forKey: .detail)
    let rawShare = try container.decodeIfPresent(String.self, forKey: .shareUrl)
    let rawUrl115 = try container.decodeIfPresent(String.self, forKey: .url115)
    shareUrl = Self.firstNonEmpty([rawShare, rawUrl115]) ?? ""
    shareCode = try container.decodeIfPresent(String.self, forKey: .shareCode) ?? ""
    let pwd1 = try container.decodeIfPresent(String.self, forKey: .receiveCode)
    let pwd2 = try container.decodeIfPresent(String.self, forKey: .codePwd)
    let pwd3 = try container.decodeIfPresent(String.self, forKey: .password)
    receiveCode = Self.firstNonEmpty([pwd1, pwd2, pwd3]) ?? ""
    let mag1 = try container.decodeIfPresent(String.self, forKey: .magnetUrl)
    let mag2 = try container.decodeIfPresent(String.self, forKey: .magnet)
    magnetUrl = Self.firstNonEmpty([mag1, mag2]) ?? ""
    let decodedUrls = try container.decodeIfPresent([String].self, forKey: .urls)
    let decodedMagnetUrls = try container.decodeIfPresent([String].self, forKey: .magnetUrls)
    urls = (decodedUrls?.isEmpty == false ? decodedUrls : decodedMagnetUrls) ?? []
    pointsCost =
      try container.decodeFlexibleIntIfPresent(forKey: .pointsCost)
      ?? container.decodeFlexibleIntIfPresent(forKey: .cost)
      ?? 0
    unlockedAtTimestamp = try container.decodeFlexibleInt64IfPresent(forKey: .unlockedAtTimestamp)
  }

  public func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(code, forKey: .code)
    try container.encodeIfPresent(message, forKey: .message)
    try container.encodeIfPresent(detail, forKey: .detail)
    try container.encode(shareUrl, forKey: .shareUrl)
    try container.encode(shareCode, forKey: .shareCode)
    try container.encode(receiveCode, forKey: .receiveCode)
    try container.encode(magnetUrl, forKey: .magnetUrl)
    try container.encode(urls, forKey: .urls)
    try container.encode(pointsCost, forKey: .pointsCost)
    try container.encodeIfPresent(unlockedAtTimestamp, forKey: .unlockedAtTimestamp)
  }

  private static func firstNonEmpty(_ candidates: [String?]) -> String? {
    for candidate in candidates {
      if let trimmed = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty
      {
        return trimmed
      }
    }
    return nil
  }
}

/// 癫影每日签到模式。
public enum Dian115SigninMode: String, Codable, Sendable {
  case normal
  case lucky
}

/// 癫影每日签到响应（`POST /api/signin`）。
public struct Dian115SigninResult: Codable, Sendable, Equatable {
  public let code: String
  public let pointsAdded: Int
  public let message: String?

  public var isSuccess: Bool {
    code == "ok" || code == "already_signed"
  }

  public var isAlreadySigned: Bool {
    code == "already_signed"
  }

  public init(code: String, pointsAdded: Int = 0, message: String? = nil) {
    self.code = code
    self.pointsAdded = pointsAdded
    self.message = message
  }

  private enum CodingKeys: String, CodingKey {
    case code
    case pointsAdded = "points_added"
    case message
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    code = try container.decodeIfPresent(String.self, forKey: .code) ?? ""
    pointsAdded = try container.decodeFlexibleIntIfPresent(forKey: .pointsAdded) ?? 0
    message = try container.decodeIfPresent(String.self, forKey: .message)
  }
}

/// 癫影授权 Cookie 条目（用于 `GET /api/auth/cookies` 解析及 `POST /api/auth/session` 提交）。
public struct Dian115AuthCookieItem: Codable, Sendable, Equatable {
  public let name: String
  public let value: String
  public let domain: String
  public let path: String

  public init(name: String, value: String, domain: String, path: String = "/") {
    self.name = name
    self.value = value
    self.domain = domain
    self.path = path
  }
}

/// 癫影网关预取 Cookie 响应（`GET /api/auth/cookies`）。
public struct Dian115AuthCookiesResponse: Codable, Sendable, Equatable {
  public let cookieString: String

  public init(cookieString: String) {
    self.cookieString = cookieString
  }

  private enum CodingKeys: String, CodingKey {
    case cookieString = "cookie_string"
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    cookieString = try container.decodeIfPresent(String.self, forKey: .cookieString) ?? ""
  }

  /// 将 `cookie_string` 拆分为面向指定域（默认 `m.dian115.com` 与 `.dian115.com`）的 Cookie 集合。
  public func parsedCookies(
    domains: [String] = ["m.dian115.com", ".dian115.com"],
    path: String = "/"
  ) -> [Dian115AuthCookieItem] {
    let pairs: [(String, String)] =
      cookieString
      .split(separator: ";")
      .compactMap { segment in
        let trimmed = segment.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let eqIndex = trimmed.firstIndex(of: "=") else { return nil }
        let name = String(trimmed[..<eqIndex]).trimmingCharacters(in: .whitespacesAndNewlines)
        let value = String(trimmed[trimmed.index(after: eqIndex)...])
          .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        return (name, value)
      }
    var result: [Dian115AuthCookieItem] = []
    for domain in domains {
      for (name, value) in pairs {
        result.append(Dian115AuthCookieItem(name: name, value: value, domain: domain, path: path))
      }
    }
    return result
  }
}

/// 癫影登录会话回传请求（`POST /api/auth/session`）。
public struct Dian115AuthSessionRequest: Codable, Sendable, Equatable {
  public let cookies: [Dian115AuthCookieItem]
  public let userData: [String: OmniJSONValue]?
  public let cookieString: String?

  public init(
    cookies: [Dian115AuthCookieItem],
    userData: [String: OmniJSONValue]? = nil,
    cookieString: String? = nil
  ) {
    self.cookies = cookies
    self.userData = userData
    self.cookieString = cookieString
  }

  private enum CodingKeys: String, CodingKey {
    case cookies
    case userData = "user_data"
    case cookieString = "cookie_string"
  }
}

/// 癫影登录会话回传响应（`POST /api/auth/session`）。
public struct Dian115AuthSessionResponse: Codable, Sendable, Equatable {
  public let success: Bool
  public let message: String?
  public let detail: String?

  public init(success: Bool, message: String? = nil, detail: String? = nil) {
    self.success = success
    self.message = message
    self.detail = detail
  }

  private enum CodingKeys: String, CodingKey {
    case success
    case message
    case detail
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    success = try container.decodeFlexibleBoolIfPresent(forKey: .success) ?? false
    message = try container.decodeIfPresent(String.self, forKey: .message)
    detail = try container.decodeIfPresent(String.self, forKey: .detail)
  }
}

// MARK: - 解码兼容扩展

extension KeyedDecodingContainer {
  func decodeFlexibleIntIfPresent(forKey key: Key) throws -> Int? {
    guard contains(key) else { return nil }
    if (try? decodeNil(forKey: key)) == true { return nil }
    if let value = try? decode(Int.self, forKey: key) { return value }
    if let value = try? decode(Double.self, forKey: key) { return Int(value) }
    if let text = try? decode(String.self, forKey: key),
      let parsed = Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
    {
      return parsed
    }
    return nil
  }

  func decodeFlexibleInt64IfPresent(forKey key: Key) throws -> Int64? {
    guard contains(key) else { return nil }
    if (try? decodeNil(forKey: key)) == true { return nil }
    if let value = try? decode(Int64.self, forKey: key) { return value }
    if let value = try? decode(Double.self, forKey: key) { return Int64(value) }
    if let text = try? decode(String.self, forKey: key),
      let parsed = Int64(text.trimmingCharacters(in: .whitespacesAndNewlines))
    {
      return parsed
    }
    return nil
  }

  func decodeFlexibleDoubleIfPresent(forKey key: Key) throws -> Double? {
    guard contains(key) else { return nil }
    if (try? decodeNil(forKey: key)) == true { return nil }
    if let value = try? decode(Double.self, forKey: key) { return value }
    if let value = try? decode(Int.self, forKey: key) { return Double(value) }
    if let text = try? decode(String.self, forKey: key),
      let parsed = Double(text.trimmingCharacters(in: .whitespacesAndNewlines))
    {
      return parsed
    }
    return nil
  }

  func decodeFlexibleBoolIfPresent(forKey key: Key) throws -> Bool? {
    guard contains(key) else { return nil }
    if (try? decodeNil(forKey: key)) == true { return nil }
    if let value = try? decode(Bool.self, forKey: key) { return value }
    if let value = try? decode(Int.self, forKey: key) { return value != 0 }
    if let text = try? decode(String.self, forKey: key) {
      switch text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
      case "true", "1", "yes": return true
      case "false", "0", "no": return false
      default: return nil
      }
    }
    return nil
  }

  func decodeFlexibleStringIfPresent(forKey key: Key) throws -> String? {
    guard contains(key) else { return nil }
    if (try? decodeNil(forKey: key)) == true { return nil }
    if let value = try? decode(String.self, forKey: key) { return value }
    if let value = try? decode(Int64.self, forKey: key) { return String(value) }
    if let value = try? decode(Double.self, forKey: key) { return String(value) }
    return nil
  }

  func decodeFlexibleStringOrJoinedArray(forKey key: Key) throws -> String? {
    guard contains(key) else { return nil }
    if (try? decodeNil(forKey: key)) == true { return nil }
    if let value = try? decode(String.self, forKey: key) { return value }
    if let value = try? decode(Int.self, forKey: key) { return String(value) }
    if let values = try? decode([String].self, forKey: key) {
      return values.joined(separator: ",")
    }
    if let values = try? decode([Int].self, forKey: key) {
      return values.map(String.init).joined(separator: ",")
    }
    return nil
  }

  func decodeFlexibleStringList(forKey key: Key) throws -> [String] {
    guard contains(key), (try? decodeNil(forKey: key)) != true else { return [] }
    if let list = try? decode([String].self, forKey: key) {
      return list
    }
    if let values = try? decode([OmniJSONValue].self, forKey: key) {
      return values.compactMap { entry in
        switch entry {
        case .string(let text):
          return text
        case .object(let dict):
          for candidateKey in ["name", "file_name", "title", "n"] {
            if case .string(let text)? = dict[candidateKey] {
              return text
            }
          }
          return nil
        default:
          return nil
        }
      }
    }
    return []
  }
}
