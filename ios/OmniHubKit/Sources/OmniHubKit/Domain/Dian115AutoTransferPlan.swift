import Foundation

/// 癫影 115 自动转存计划，将解锁结果与候选分享条目规范化为纯领域值对象。
public struct Dian115AutoTransferPlan: Sendable, Equatable {
  /// 展示标题（优先取条目文件名，空值时回退到调用方提供的标题）。
  public let title: String
  /// 媒体类型标识（如 `movie`、`tv` 等）。
  public let mediaType: String
  /// 关联的癫影分享条目。
  public let shareItem: Dian115ShareItem?
  /// 115 分享链接（去除首尾空白后非空时有效，且优先级高于离线链接）。
  public let shareUrl: String?
  /// 115 分享提取码（去除首尾空白后非空时有效）。
  public let receiveCode: String?
  /// 首选离线下载链接（对应 `magnetUrls.first`）。
  public let magnetUrl: String?
  /// 有序且去重后的离线下载候选链接列表。
  public let magnetUrls: [String]

  /// 是否具备可转存条件：存在有效 115 分享链接或至少一条有效离线候选链接。
  public var isTransferable: Bool {
    let hasShareUrl = !(shareUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
    let hasOfflineUrl =
      !(magnetUrl?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
      || magnetUrls.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    return hasShareUrl || hasOfflineUrl
  }

  /// 创建癫影 115 自动转存计划实例。
  public init(
    title: String,
    mediaType: String,
    shareItem: Dian115ShareItem? = nil,
    shareUrl: String? = nil,
    receiveCode: String? = nil,
    magnetUrl: String? = nil,
    magnetUrls: [String] = []
  ) {
    self.title = title
    self.mediaType = mediaType
    self.shareItem = shareItem
    self.shareUrl = shareUrl
    self.receiveCode = receiveCode
    self.magnetUrl = magnetUrl
    self.magnetUrls = magnetUrls
  }

  /// 将癫影分享条目与解锁结果映射为规范化的 115 转存计划。
  ///
  /// - Parameters:
  ///   - item: 癫影分享条目。
  ///   - unlock: 解锁接口返回结果。
  ///   - fallbackTitle: 当 `item.fileName` 为空或全空白时使用的回退标题。
  ///   - mediaType: 媒体类型标识。
  /// - Returns: 规范化后的 `Dian115AutoTransferPlan`。
  public static func make(
    item: Dian115ShareItem,
    unlock: Dian115UnlockResult,
    fallbackTitle: String,
    mediaType: String
  ) -> Dian115AutoTransferPlan {
    let resolvedTitle =
      firstNonEmptyTrimmed([item.fileName, fallbackTitle]) ?? ""
    let resolvedMediaType = mediaType.trimmingCharacters(in: .whitespacesAndNewlines)

    let trimmedShareUrl = unlock.shareUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedShareUrl = trimmedShareUrl.isEmpty ? nil : trimmedShareUrl

    let trimmedReceiveCode = unlock.receiveCode.trimmingCharacters(in: .whitespacesAndNewlines)
    let resolvedReceiveCode = trimmedReceiveCode.isEmpty ? nil : trimmedReceiveCode

    if let resolvedShareUrl {
      return Dian115AutoTransferPlan(
        title: resolvedTitle,
        mediaType: resolvedMediaType,
        shareItem: item,
        shareUrl: resolvedShareUrl,
        receiveCode: resolvedReceiveCode,
        magnetUrl: nil,
        magnetUrls: []
      )
    }

    var offlineCandidates: [String] = []
    var seen = Set<String>()

    func appendUnique(_ raw: String?) {
      guard let raw else { return }
      let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty, seen.insert(trimmed).inserted else { return }
      offlineCandidates.append(trimmed)
    }

    for url in unlock.urls {
      appendUnique(url)
    }
    appendUnique(unlock.magnetUrl)

    if offlineCandidates.isEmpty {
      for url in item.resolvedOfflineUrls {
        appendUnique(url)
      }
    }

    return Dian115AutoTransferPlan(
      title: resolvedTitle,
      mediaType: resolvedMediaType,
      shareItem: item,
      shareUrl: nil,
      receiveCode: resolvedReceiveCode,
      magnetUrl: offlineCandidates.first,
      magnetUrls: offlineCandidates
    )
  }

  private static func firstNonEmptyTrimmed(_ candidates: [String?]) -> String? {
    for candidate in candidates {
      guard let candidate else { continue }
      let trimmed = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        return trimmed
      }
    }
    return nil
  }
}
