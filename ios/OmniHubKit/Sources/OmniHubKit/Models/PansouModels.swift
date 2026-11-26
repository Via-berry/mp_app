import Foundation

/// PanSou 健康检查响应（`GET /api/health`）。
public struct PansouHealthResponse: Codable, Sendable, Equatable {
  public let status: String?
  public let ok: Bool?
  public let message: String?

  public var isHealthy: Bool {
    if let ok { return ok }
    if let status {
      let lower = status.lowercased()
      return lower == "ok" || lower == "healthy" || lower == "up"
    }
    return true
  }

  public init(status: String? = nil, ok: Bool? = nil, message: String? = nil) {
    self.status = status
    self.ok = ok
    self.message = message
  }
}

/// PanSou 网盘/离线渠道标识；支持预置优先级渠道并保留其余未知渠道。
public struct PansouItemType: RawRepresentable, Hashable, Codable, Sendable {
  public let rawValue: String

  public init(rawValue: String) {
    self.rawValue = rawValue
  }

  public static let pan115 = PansouItemType(rawValue: "115")
  public static let quark = PansouItemType(rawValue: "quark")
  public static let aliyun = PansouItemType(rawValue: "aliyun")
  public static let baidu = PansouItemType(rawValue: "baidu")
  public static let xunlei = PansouItemType(rawValue: "xunlei")
  public static let uc = PansouItemType(rawValue: "uc")
  public static let tianyi = PansouItemType(rawValue: "tianyi")
  public static let pan123 = PansouItemType(rawValue: "123pan")
  public static let magnet = PansouItemType(rawValue: "magnet")
  public static let ed2k = PansouItemType(rawValue: "ed2k")
  public static let other = PansouItemType(rawValue: "other")

  /// 规范约定的默认渠道抽取顺序。
  public static let extractionOrder: [PansouItemType] = [
    .pan115, .quark, .aliyun, .baidu, .xunlei, .uc, .tianyi, .pan123, .magnet, .ed2k,
  ]

  /// 协议优先于域名判定：先识别 `magnet:?` 与 `ed2k://`，再匹配各网盘域名，最后回退给定渠道类型。
  public static func fromRaw(_ rawUrl: String, fallbackType: String? = nil) -> PansouItemType {
    let trimmed = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    let lower = trimmed.lowercased()

    // 1. 协议优先判定（防止携带 udp://tracker.115.com 的磁力或含网盘域名的 ed2k 被误判）。
    if lower.hasPrefix("magnet:?") || lower.hasPrefix("magnet:?xt=") {
      return .magnet
    }
    if lower.hasPrefix("ed2k://") {
      return .ed2k
    }

    // 2. 网盘分享域名匹配（优先解析 URL host，无 scheme 时按首段剥离路径与端口）。
    let host: String
    if let parsedHost = URL(string: trimmed)?.host?.lowercased(), !parsedHost.isEmpty {
      host = parsedHost
    } else {
      let firstSegment = lower.split(separator: "/", maxSplits: 1).first.map(String.init) ?? lower
      host = firstSegment.split(separator: ":").first.map(String.init) ?? firstSegment
    }
    if matchesDomain(host, domains: ["115.com", "115cdn.com", "anxia.com"]) {
      return .pan115
    }
    if matchesDomain(host, domains: ["quark.cn"]) {
      return .quark
    }
    if matchesDomain(host, domains: ["alipan.com", "aliyundrive.com"]) {
      return .aliyun
    }
    if matchesDomain(host, domains: ["baidu.com"]) {
      return .baidu
    }
    if matchesDomain(host, domains: ["xunlei.com"]) {
      return .xunlei
    }
    if matchesDomain(host, domains: ["drive.uc.cn", "uc.cn"]) {
      return .uc
    }
    if matchesDomain(host, domains: ["189.cn"]) {
      return .tianyi
    }
    if matchesDomain(host, domains: ["123pan.com", "123684.com", "123865.com"]) {
      return .pan123
    }

    if let fallback = fallbackType?.trimmingCharacters(in: .whitespacesAndNewlines),
      !fallback.isEmpty
    {
      return PansouItemType(rawValue: fallback)
    }
    return .other
  }

  private static func matchesDomain(_ hostOrText: String, domains: [String]) -> Bool {
    for domain in domains {
      if hostOrText == domain || hostOrText.hasSuffix(".\(domain)") {
        return true
      }
      if hostOrText.contains("://\(domain)") || hostOrText.contains(".\(domain)/")
        || hostOrText.contains("://\(domain)/")
      {
        return true
      }
    }
    return false
  }
}

/// PanSou `merged_by_type[typeKey][]` 原始单条 JSON 结构。
public struct PansouRawItem: Codable, Sendable, Equatable {
  public let url: String
  public let urls: [String]?
  public let password: String?
  public let note: String?
  public let datetime: String?
  public let source: String?
  public let images: [String]?

  public init(
    url: String,
    urls: [String]? = nil,
    password: String? = nil,
    note: String? = nil,
    datetime: String? = nil,
    source: String? = nil,
    images: [String]? = nil
  ) {
    self.url = url
    self.urls = urls
    self.password = password
    self.note = note
    self.datetime = datetime
    self.source = source
    self.images = images
  }

  private enum CodingKeys: String, CodingKey {
    case url
    case urls
    case password
    case note
    case datetime
    case source
    case images
  }

  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    url = try container.decodeIfPresent(String.self, forKey: .url) ?? ""
    urls = try container.decodeIfPresent([String].self, forKey: .urls)
    password = try container.decodeIfPresent(String.self, forKey: .password)
    note = try container.decodeIfPresent(String.self, forKey: .note)
    datetime = try container.decodeIfPresent(String.self, forKey: .datetime)
    source = try container.decodeIfPresent(String.self, forKey: .source)
    images = try container.decodeIfPresent([String].self, forKey: .images)
  }
}

/// 从 `note` 与 `url` 正则解析出的结构化资源标签。
public struct PansouParsedMetadata: Sendable, Equatable {
  public let cleanTitle: String
  public let resolution: String?
  public let videoCodec: String?
  public let audioCodec: String?
  public let hdr: String?
  public let hasChineseSubtitle: Bool
  public let season: Int?
  public let sizeText: String?

  public init(
    cleanTitle: String,
    resolution: String? = nil,
    videoCodec: String? = nil,
    audioCodec: String? = nil,
    hdr: String? = nil,
    hasChineseSubtitle: Bool = false,
    season: Int? = nil,
    sizeText: String? = nil
  ) {
    self.cleanTitle = cleanTitle
    self.resolution = resolution
    self.videoCodec = videoCodec
    self.audioCodec = audioCodec
    self.hdr = hdr
    self.hasChineseSubtitle = hasChineseSubtitle
    self.season = season
    self.sizeText = sizeText
  }
}

/// PanSou 解析后的搜索结果条目；`urls` 仅供分享列表展示，绝不进入离线采集器。
public struct PansouItem: Sendable, Equatable, Identifiable {
  public let id: String
  public let type: PansouItemType
  public let url: String
  public let urls: [String]
  public let password: String
  public let note: String
  public let datetime: String
  public let source: String
  public let images: [String]
  public let metadata: PansouParsedMetadata
  public let magnetUrl: String?

  public init(
    id: String,
    type: PansouItemType,
    url: String,
    urls: [String] = [],
    password: String = "",
    note: String = "",
    datetime: String = "",
    source: String = "",
    images: [String] = [],
    metadata: PansouParsedMetadata,
    magnetUrl: String? = nil
  ) {
    self.id = id
    self.type = type
    self.url = url
    self.urls = urls
    self.password = password
    self.note = note
    self.datetime = datetime
    self.source = source
    self.images = images
    self.metadata = metadata
    self.magnetUrl = magnetUrl
  }
}

/// PanSou 聚合搜索响应（`GET /api/search?res=merge`）。
public struct PansouSearchResponse: Sendable, Equatable {
  public let total: Int
  public let items: [PansouItem]
  public let groupedByType: [PansouItemType: [PansouItem]]
  public let orderedChannels: [PansouItemType]

  public init(
    total: Int,
    items: [PansouItem],
    groupedByType: [PansouItemType: [PansouItem]],
    orderedChannels: [PansouItemType]
  ) {
    self.total = total
    self.items = items
    self.groupedByType = groupedByType
    self.orderedChannels = orderedChannels
  }
}

/// 115 分享免登快照测容结果（`GET https://webapi.115.com/share/snap`）。
public struct Pan115ShareSnapInfo: Sendable, Equatable {
  public let isValid: Bool
  public let shareCode: String
  public let title: String?
  public let fileSizeBytes: Int64
  public let formattedSize: String
  public let fileCount: Int
  public let errorMessage: String?

  public init(
    isValid: Bool,
    shareCode: String,
    title: String? = nil,
    fileSizeBytes: Int64 = 0,
    formattedSize: String = "",
    fileCount: Int = 0,
    errorMessage: String? = nil
  ) {
    self.isValid = isValid
    self.shareCode = shareCode
    self.title = title
    self.fileSizeBytes = fileSizeBytes
    self.formattedSize = formattedSize
    self.fileCount = fileCount
    self.errorMessage = errorMessage
  }
}
