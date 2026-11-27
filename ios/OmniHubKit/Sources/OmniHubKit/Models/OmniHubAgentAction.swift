import Foundation

/// OmniHub Agent 交互卡片契约相关全局常量。
public enum OmniHubAgentActionContract {
  /// 当前支持的契约版本号。
  public static let schemaVersion: Int = 1
  /// Action ID 固定前缀。
  public static let actionIDPrefix: String = "ohact_"
  /// Action ID 最小长度（`ohact_` + 1 个合法字符）。
  public static let actionIDMinLength: Int = 7
  /// Action ID 最大长度。
  public static let actionIDMaxLength: Int = 64
  /// 共享标记前缀。
  public static let markerPrefix: String = "[omnihub-action:"
  /// 共享标记后缀。
  public static let markerSuffix: String = "]"
}

/// OmniHub Agent 动作契约校验与标记解析错误。
public enum OmniHubAgentActionValidationError: Error, Sendable, Equatable {
  /// 不支持的契约版本号。
  case unsupportedSchemaVersion(Int)
  /// 非法的 `action_id` 格式。
  case invalidActionID(String)
  /// 必填文本字段为空或仅含空白字符。
  case emptyOrBlankField(String)
  /// 文本字段长度超过允许上限。
  case fieldTooLong(field: String, max: Int, actual: Int)
  /// 文本字段长度低于允许下限。
  case fieldTooShort(field: String, min: Int, actual: Int)
  /// 文本字段包含非法控制字符。
  case invalidControlCharacter(String)
  /// 标识或链接字段包含不允许的空白字符。
  case unexpectedWhitespace(String)
  /// 数值字段必须为正数。
  case nonPositiveField(field: String, value: Int64)
  /// 数值字段不能为负数。
  case negativeField(field: String, value: Int64)
  /// 数值字段超出允许范围。
  case outOfRangeField(field: String, min: Int64, max: Int64, actual: Int64)
  /// 集合字段元素数量超出上限。
  case tooManyItems(field: String, max: Int, actual: Int)
  /// 结果状态与 `success` 布尔值语义矛盾。
  case invalidStateResultCombination(state: OmniHubAgentActionState, success: Bool)
  /// URL 字段格式或协议不符合安全约束。
  case invalidURLField(field: String, reason: String)
  /// 非法的 OmniHub Action 内联标记。
  case invalidMarker(String)
}

/// 动作生命周期状态枚举。
public enum OmniHubAgentActionState: String, Codable, Sendable, Equatable, CaseIterable {
  /// 助手已提议，等待用户确认。
  case proposed
  /// 客户端已认领执行权。
  case claimed
  /// 正在执行解锁或转存。
  case executing
  /// 已成功完成。
  case succeeded
  /// 执行失败。
  case failed
  /// 已超过有效期。
  case expired
  /// 已被用户或系统取消。
  case cancelled
}

/// 媒体类型（同时用于媒体元数据与目标目录分类）。
public enum OmniHubAgentMediaType: String, Codable, Sendable, Equatable, CaseIterable {
  /// 电影。
  case movie
  /// 剧集。
  case tv
}

/// 候选资源来源。
public enum OmniHubAgentCandidateSource: String, Codable, Sendable, Equatable, CaseIterable {
  /// 癫影 115。
  case dian115
  /// PanSou 聚合检索。
  case pansou
}

/// 动作操作类型（v1 仅支持解锁并转存）。
public enum OmniHubAgentOperationKind: String, Codable, Sendable, Equatable, CaseIterable {
  /// 解锁资源并转存至目标网盘。
  case unlockAndTransfer = "unlock_and_transfer"
}

/// 动作目标网盘（v1 仅支持 115 网盘）。
public enum OmniHubAgentOperationTarget: String, Codable, Sendable, Equatable, CaseIterable {
  /// 115 网盘。
  case pan115
}

/// 动作关联的 TMDB 媒体信息。
public struct OmniHubAgentMedia: Codable, Sendable, Equatable {
  /// TMDB 媒体唯一数字 ID（必须大于 0）。
  public let tmdbId: Int64
  /// 媒体类型（电影或剧集）。
  public let mediaType: OmniHubAgentMediaType
  /// 媒体展示标题。
  public let title: String
  /// 可选上映或首播年份。
  public let year: Int?
  /// 可选分季编号（从 0 开始）。
  public let season: Int?

  /// 初始化媒体信息模型。
  public init(
    tmdbId: Int64,
    mediaType: OmniHubAgentMediaType,
    title: String,
    year: Int? = nil,
    season: Int? = nil
  ) {
    self.tmdbId = tmdbId
    self.mediaType = mediaType
    self.title = title
    self.year = year
    self.season = season
  }

  private enum CodingKeys: String, CodingKey {
    case tmdbId = "tmdb_id"
    case mediaType = "media_type"
    case title
    case year
    case season
  }

  /// 校验媒体元数据的正数、长度与数值范围约束。
  public func validate() throws {
    if tmdbId <= 0 {
      throw OmniHubAgentActionValidationError.nonPositiveField(
        field: "media.tmdb_id",
        value: tmdbId
      )
    }
    try OmniHubAgentValidation.validateTextField(
      field: "media.title",
      value: title,
      maxLength: 256,
      allowNewlines: false
    )
    if let year, !(1800...2100).contains(year) {
      throw OmniHubAgentActionValidationError.outOfRangeField(
        field: "media.year",
        min: 1800,
        max: 2100,
        actual: Int64(year)
      )
    }
    if let season, !(0...1000).contains(season) {
      throw OmniHubAgentActionValidationError.outOfRangeField(
        field: "media.season",
        min: 0,
        max: 1000,
        actual: Int64(season)
      )
    }
  }
}

/// 助手推荐的候选资源摘要。
public struct OmniHubAgentCandidate: Codable, Sendable, Equatable {
  /// 候选来源（`dian115` 或 `pansou`）。
  public let source: OmniHubAgentCandidateSource
  /// 来源侧候选唯一标识。
  public let candidateId: String
  /// 面向用户的候选资源标题。
  public let displayTitle: String
  /// 可选分辨率标签（如 `4K`、`1080P`）。
  public let resolution: String?
  /// 可选视频编码标签。
  public let videoCodec: String?
  /// 可选音频编码标签。
  public let audioCodec: String?
  /// 可选 HDR 规格标签。
  public let hdr: String?
  /// 是否包含中文字幕。
  public let hasChineseSubtitle: Bool
  /// 文件总体积（字节，非负）。
  public let sizeBytes: Int64
  /// 历史使用或转存次数（非负）。
  public let useCount: Int
  /// 预计解锁消耗积分（非负）。
  public let unlockCost: Int
  /// 助手给出的推荐说明。
  public let recommendation: String

  /// 初始化候选资源摘要模型。
  public init(
    source: OmniHubAgentCandidateSource,
    candidateId: String,
    displayTitle: String,
    resolution: String? = nil,
    videoCodec: String? = nil,
    audioCodec: String? = nil,
    hdr: String? = nil,
    hasChineseSubtitle: Bool,
    sizeBytes: Int64,
    useCount: Int,
    unlockCost: Int,
    recommendation: String
  ) {
    self.source = source
    self.candidateId = candidateId
    self.displayTitle = displayTitle
    self.resolution = resolution
    self.videoCodec = videoCodec
    self.audioCodec = audioCodec
    self.hdr = hdr
    self.hasChineseSubtitle = hasChineseSubtitle
    self.sizeBytes = sizeBytes
    self.useCount = useCount
    self.unlockCost = unlockCost
    self.recommendation = recommendation
  }

  private enum CodingKeys: String, CodingKey {
    case source
    case candidateId = "candidate_id"
    case displayTitle = "display_title"
    case resolution
    case videoCodec = "video_codec"
    case audioCodec = "audio_codec"
    case hdr
    case hasChineseSubtitle = "has_chinese_subtitle"
    case sizeBytes = "size_bytes"
    case useCount = "use_count"
    case unlockCost = "unlock_cost"
    case recommendation
  }

  /// 校验候选资源各文本边界与非负数值约束。
  public func validate() throws {
    try OmniHubAgentValidation.validateTextField(
      field: "candidate.candidate_id",
      value: candidateId,
      maxLength: 128,
      allowNewlines: false
    )
    try OmniHubAgentValidation.validateTextField(
      field: "candidate.display_title",
      value: displayTitle,
      maxLength: 512,
      allowNewlines: false
    )
    if let resolution {
      try OmniHubAgentValidation.validateTextField(
        field: "candidate.resolution",
        value: resolution,
        maxLength: 64,
        allowNewlines: false
      )
    }
    if let videoCodec {
      try OmniHubAgentValidation.validateTextField(
        field: "candidate.video_codec",
        value: videoCodec,
        maxLength: 64,
        allowNewlines: false
      )
    }
    if let audioCodec {
      try OmniHubAgentValidation.validateTextField(
        field: "candidate.audio_codec",
        value: audioCodec,
        maxLength: 64,
        allowNewlines: false
      )
    }
    if let hdr {
      try OmniHubAgentValidation.validateTextField(
        field: "candidate.hdr",
        value: hdr,
        maxLength: 64,
        allowNewlines: false
      )
    }
    if sizeBytes < 0 {
      throw OmniHubAgentActionValidationError.negativeField(
        field: "candidate.size_bytes",
        value: sizeBytes
      )
    }
    if useCount < 0 {
      throw OmniHubAgentActionValidationError.negativeField(
        field: "candidate.use_count",
        value: Int64(useCount)
      )
    }
    if unlockCost < 0 {
      throw OmniHubAgentActionValidationError.negativeField(
        field: "candidate.unlock_cost",
        value: Int64(unlockCost)
      )
    }
    try OmniHubAgentValidation.validateTextField(
      field: "candidate.recommendation",
      value: recommendation,
      maxLength: 256,
      allowNewlines: false
    )
  }
}

/// 动作执行操作定义。
public struct OmniHubAgentOperation: Codable, Sendable, Equatable {
  /// 操作类型（v1 仅支持 `unlock_and_transfer`）。
  public let kind: OmniHubAgentOperationKind
  /// 目标网盘（v1 仅支持 `pan115`）。
  public let target: OmniHubAgentOperationTarget
  /// 目标网盘目录分类（`movie` 或 `tv`）。
  public let directoryKind: OmniHubAgentMediaType

  /// 初始化操作定义模型。
  public init(
    kind: OmniHubAgentOperationKind = .unlockAndTransfer,
    target: OmniHubAgentOperationTarget = .pan115,
    directoryKind: OmniHubAgentMediaType
  ) {
    self.kind = kind
    self.target = target
    self.directoryKind = directoryKind
  }

  private enum CodingKeys: String, CodingKey {
    case kind
    case target
    case directoryKind = "directory_kind"
  }
}

/// 动作风险提示标记。
public struct OmniHubAgentRisk: Codable, Sendable, Equatable {
  /// 是否会消耗积分。
  public let spendsPoints: Bool
  /// 是否会写入远端网盘文件。
  public let writesRemoteFiles: Bool

  /// 初始化风险标记模型。
  public init(spendsPoints: Bool, writesRemoteFiles: Bool) {
    self.spendsPoints = spendsPoints
    self.writesRemoteFiles = writesRemoteFiles
  }

  private enum CodingKeys: String, CodingKey {
    case spendsPoints = "spends_points"
    case writesRemoteFiles = "writes_remote_files"
  }
}

/// 智能助手交互卡片主契约（v1）。
public struct OmniHubAgentAction: Codable, Sendable, Equatable {
  /// 契约版本号（v1 固定为 `1`）。
  public let schemaVersion: Int
  /// `ohact_` 前缀的安全动作唯一标识。
  public let actionId: String
  /// 当前动作状态。
  public let state: OmniHubAgentActionState
  /// 关联媒体元数据。
  public let media: OmniHubAgentMedia
  /// 推荐候选资源。
  public let candidate: OmniHubAgentCandidate
  /// 拟执行的网盘操作定义。
  public let operation: OmniHubAgentOperation
  /// 操作风险提示。
  public let risk: OmniHubAgentRisk
  /// 动作过期 Unix 秒级时间戳（正整数）。
  public let expiresAt: Int64
  /// 可选降级或回退说明。
  public let fallbackReason: String?
  /// 可选状态最后更新 Unix 秒级时间戳（正整数）。
  public let updatedAt: Int64?

  /// 初始化智能助手交互卡片主契约。
  public init(
    schemaVersion: Int = OmniHubAgentActionContract.schemaVersion,
    actionId: String,
    state: OmniHubAgentActionState,
    media: OmniHubAgentMedia,
    candidate: OmniHubAgentCandidate,
    operation: OmniHubAgentOperation,
    risk: OmniHubAgentRisk,
    expiresAt: Int64,
    fallbackReason: String? = nil,
    updatedAt: Int64? = nil
  ) {
    self.schemaVersion = schemaVersion
    self.actionId = actionId
    self.state = state
    self.media = media
    self.candidate = candidate
    self.operation = operation
    self.risk = risk
    self.expiresAt = expiresAt
    self.fallbackReason = fallbackReason
    self.updatedAt = updatedAt
  }

  private enum CodingKeys: String, CodingKey {
    case schemaVersion = "schema_version"
    case actionId = "action_id"
    case state
    case media
    case candidate
    case operation
    case risk
    case expiresAt = "expires_at"
    case fallbackReason = "fallback_reason"
    case updatedAt = "updated_at"
  }

  /// 校验卡片契约全部版本、标识、字段边界与时间戳约束。
  public func validate() throws {
    try OmniHubAgentValidation.validateSchemaVersion(schemaVersion)
    try OmniHubAgentActionMarker.validateActionID(actionId)
    try media.validate()
    try candidate.validate()
    if expiresAt <= 0 {
      throw OmniHubAgentActionValidationError.nonPositiveField(
        field: "expires_at",
        value: expiresAt
      )
    }
    if let fallbackReason {
      try OmniHubAgentValidation.validateTextField(
        field: "fallback_reason",
        value: fallbackReason,
        maxLength: 512,
        allowNewlines: true
      )
    }
    if let updatedAt, updatedAt <= 0 {
      throw OmniHubAgentActionValidationError.nonPositiveField(
        field: "updated_at",
        value: updatedAt
      )
    }
  }

  /// 判断动作在指定 Unix 秒级时间戳是否已过期。
  public func isExpired(nowUnixSeconds: Int64) -> Bool {
    nowUnixSeconds >= expiresAt
  }

  /// 从 JSON 数据解码并执行严格契约校验（对未知可选字段前向兼容）。
  public static func decodeAndValidate(from data: Data) throws -> Self {
    let decoded = try JSONDecoder().decode(Self.self, from: data)
    try decoded.validate()
    return decoded
  }
}

/// 认领响应中供原生执行器消费的执行参数（不含 Cookie、Bearer、JWT 或 Keychain 敏感信息）。
public struct OmniHubAgentActionExecution: Codable, Sendable, Equatable {
  /// 待解锁或转存的分享 ID。
  public let shareId: String
  /// 可选源站资源 ID。
  public let resourceId: String?
  /// 分享渠道类型标识（如 `115`、`offline`、`magnet`）。
  public let shareKind: String
  /// 可选文件或目录名称。
  public let fileName: String?
  /// 可选剧集分季号。
  public let season: Int?
  /// 可选已解锁分享链接（仅限 http/https）。
  public let shareUrl: String?
  /// 可选分享提取码。
  public let receiveCode: String?
  /// 离线或磁力候选链接列表。
  public let offlineUrls: [String]
  /// 预计解锁消耗积分（非负）。
  public let expectedUnlockCost: Int

  /// 初始化原生执行器参数模型。
  public init(
    shareId: String,
    resourceId: String? = nil,
    shareKind: String,
    fileName: String? = nil,
    season: Int? = nil,
    shareUrl: String? = nil,
    receiveCode: String? = nil,
    offlineUrls: [String] = [],
    expectedUnlockCost: Int
  ) {
    self.shareId = shareId
    self.resourceId = resourceId
    self.shareKind = shareKind
    self.fileName = fileName
    self.season = season
    self.shareUrl = shareUrl
    self.receiveCode = receiveCode
    self.offlineUrls = offlineUrls
    self.expectedUnlockCost = expectedUnlockCost
  }

  private enum CodingKeys: String, CodingKey {
    case shareId = "share_id"
    case resourceId = "resource_id"
    case shareKind = "share_kind"
    case fileName = "file_name"
    case season
    case shareUrl = "share_url"
    case receiveCode = "receive_code"
    case offlineUrls = "offline_urls"
    case expectedUnlockCost = "expected_unlock_cost"
  }

  /// 从解码器读取执行参数，缺失或为 `null` 的 `offline_urls` 默认归约为空数组。
  public init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    shareId = try container.decode(String.self, forKey: .shareId)
    resourceId = try container.decodeIfPresent(String.self, forKey: .resourceId)
    shareKind = try container.decode(String.self, forKey: .shareKind)
    fileName = try container.decodeIfPresent(String.self, forKey: .fileName)
    season = try container.decodeIfPresent(Int.self, forKey: .season)
    shareUrl = try container.decodeIfPresent(String.self, forKey: .shareUrl)
    receiveCode = try container.decodeIfPresent(String.self, forKey: .receiveCode)
    offlineUrls = try container.decodeIfPresent([String].self, forKey: .offlineUrls) ?? []
    expectedUnlockCost = try container.decode(Int.self, forKey: .expectedUnlockCost)
  }

  /// 校验执行参数与分享/离线链接边界。
  public func validate() throws {
    try OmniHubAgentValidation.validateTextField(
      field: "execution.share_id",
      value: shareId,
      maxLength: 128,
      allowNewlines: false
    )
    if let resourceId {
      try OmniHubAgentValidation.validateTextField(
        field: "execution.resource_id",
        value: resourceId,
        maxLength: 128,
        allowNewlines: false
      )
    }
    try OmniHubAgentValidation.validateTokenField(
      field: "execution.share_kind",
      value: shareKind,
      minLength: 1,
      maxLength: 32
    )
    if let fileName {
      try OmniHubAgentValidation.validateTextField(
        field: "execution.file_name",
        value: fileName,
        maxLength: 512,
        allowNewlines: false
      )
    }
    if let season, !(0...1000).contains(season) {
      throw OmniHubAgentActionValidationError.outOfRangeField(
        field: "execution.season",
        min: 0,
        max: 1000,
        actual: Int64(season)
      )
    }
    if let shareUrl {
      try OmniHubAgentValidation.validateShareURL(field: "execution.share_url", rawURL: shareUrl)
    }
    if let receiveCode {
      try OmniHubAgentValidation.validateTextField(
        field: "execution.receive_code",
        value: receiveCode,
        maxLength: 64,
        allowNewlines: false
      )
    }
    if offlineUrls.count > 200 {
      throw OmniHubAgentActionValidationError.tooManyItems(
        field: "execution.offline_urls",
        max: 200,
        actual: offlineUrls.count
      )
    }
    for entry in offlineUrls {
      try OmniHubAgentValidation.validateOfflineURL(
        field: "execution.offline_urls",
        rawURL: entry
      )
    }
    if expectedUnlockCost < 0 {
      throw OmniHubAgentActionValidationError.negativeField(
        field: "execution.expected_unlock_cost",
        value: Int64(expectedUnlockCost)
      )
    }
  }
}

/// 原生端认领动作后的响应契约（v1）。
public struct OmniHubAgentActionClaim: Codable, Sendable, Equatable {
  /// 契约版本号（v1 固定为 `1`）。
  public let schemaVersion: Int
  /// `ohact_` 前缀的动作唯一标识。
  public let actionId: String
  /// 认领后的动作状态。
  public let state: OmniHubAgentActionState
  /// 候选资源来源。
  public let source: OmniHubAgentCandidateSource
  /// 一次性认领令牌。
  public let claimToken: String
  /// 单调递增认领版本号（正整数）。
  public let claimVersion: Int
  /// 过期 Unix 秒级时间戳（正整数）。
  public let expiresAt: Int64
  /// 关联媒体元数据。
  public let media: OmniHubAgentMedia
  /// 拟执行的网盘操作定义。
  public let operation: OmniHubAgentOperation
  /// 操作风险提示。
  public let risk: OmniHubAgentRisk
  /// 执行器所需的最小化分享与离线参数。
  public let execution: OmniHubAgentActionExecution

  /// 初始化认领响应契约模型。
  public init(
    schemaVersion: Int = OmniHubAgentActionContract.schemaVersion,
    actionId: String,
    state: OmniHubAgentActionState,
    source: OmniHubAgentCandidateSource,
    claimToken: String,
    claimVersion: Int,
    expiresAt: Int64,
    media: OmniHubAgentMedia,
    operation: OmniHubAgentOperation,
    risk: OmniHubAgentRisk,
    execution: OmniHubAgentActionExecution
  ) {
    self.schemaVersion = schemaVersion
    self.actionId = actionId
    self.state = state
    self.source = source
    self.claimToken = claimToken
    self.claimVersion = claimVersion
    self.expiresAt = expiresAt
    self.media = media
    self.operation = operation
    self.risk = risk
    self.execution = execution
  }

  private enum CodingKeys: String, CodingKey {
    case schemaVersion = "schema_version"
    case actionId = "action_id"
    case state
    case source
    case claimToken = "claim_token"
    case claimVersion = "claim_version"
    case expiresAt = "expires_at"
    case media
    case operation
    case risk
    case execution
  }

  /// 校验认领响应全部版本、令牌、时间戳与执行参数约束。
  public func validate() throws {
    try OmniHubAgentValidation.validateSchemaVersion(schemaVersion)
    try OmniHubAgentActionMarker.validateActionID(actionId)
    try OmniHubAgentValidation.validateTokenField(
      field: "claim_token",
      value: claimToken,
      minLength: 8,
      maxLength: 256
    )
    if claimVersion <= 0 {
      throw OmniHubAgentActionValidationError.nonPositiveField(
        field: "claim_version",
        value: Int64(claimVersion)
      )
    }
    if expiresAt <= 0 {
      throw OmniHubAgentActionValidationError.nonPositiveField(
        field: "expires_at",
        value: expiresAt
      )
    }
    try media.validate()
    try execution.validate()
  }

  /// 判断认领在指定 Unix 秒级时间戳是否已过期。
  public func isExpired(nowUnixSeconds: Int64) -> Bool {
    nowUnixSeconds >= expiresAt
  }

  /// 从 JSON 数据解码并执行严格契约校验（对未知可选字段前向兼容）。
  public static func decodeAndValidate(from data: Data) throws -> Self {
    let decoded = try JSONDecoder().decode(Self.self, from: data)
    try decoded.validate()
    return decoded
  }
}

/// 原生端执行完成或失败后回传服务端的精简结果契约（v1）。
public struct OmniHubAgentActionResult: Codable, Sendable, Equatable {
  /// 契约版本号（v1 固定为 `1`）。
  public let schemaVersion: Int
  /// `ohact_` 前缀的动作唯一标识。
  public let actionId: String
  /// 结果上报对应的最终或阶段性状态。
  public let state: OmniHubAgentActionState
  /// 执行阶段标识（如 `claim`、`unlock`、`transfer`）。
  public let stage: String
  /// 是否执行成功。
  public let success: Bool
  /// 可选标准化错误分类码。
  public let errorCategory: String?
  /// 安全脱敏的状态说明消息。
  public let message: String
  /// 本次新增转存或离线任务数量（非负）。
  public let addedCount: Int
  /// 目标目录已存在而跳过的数量（非负）。
  public let alreadyExistsCount: Int
  /// 可选实际转存目标目录展示名。
  public let transferredDirectory: String?

  /// 初始化执行结果回传请求模型。
  public init(
    schemaVersion: Int = OmniHubAgentActionContract.schemaVersion,
    actionId: String,
    state: OmniHubAgentActionState,
    stage: String,
    success: Bool,
    errorCategory: String? = nil,
    message: String,
    addedCount: Int,
    alreadyExistsCount: Int,
    transferredDirectory: String? = nil
  ) {
    self.schemaVersion = schemaVersion
    self.actionId = actionId
    self.state = state
    self.stage = stage
    self.success = success
    self.errorCategory = errorCategory
    self.message = message
    self.addedCount = addedCount
    self.alreadyExistsCount = alreadyExistsCount
    self.transferredDirectory = transferredDirectory
  }

  private enum CodingKeys: String, CodingKey {
    case schemaVersion = "schema_version"
    case actionId = "action_id"
    case state
    case stage
    case success
    case errorCategory = "error_category"
    case message
    case addedCount = "added_count"
    case alreadyExistsCount = "already_exists_count"
    case transferredDirectory = "transferred_directory"
  }

  /// 校验结果回传契约的字段边界、非负计数与状态一致性。
  public func validate() throws {
    try OmniHubAgentValidation.validateSchemaVersion(schemaVersion)
    try OmniHubAgentActionMarker.validateActionID(actionId)
    try OmniHubAgentValidation.validateTokenField(
      field: "stage",
      value: stage,
      minLength: 1,
      maxLength: 64
    )
    if let errorCategory {
      try OmniHubAgentValidation.validateTokenField(
        field: "error_category",
        value: errorCategory,
        minLength: 1,
        maxLength: 64
      )
    }
    try OmniHubAgentValidation.validateTextField(
      field: "message",
      value: message,
      maxLength: 512,
      allowNewlines: true
    )
    if addedCount < 0 {
      throw OmniHubAgentActionValidationError.negativeField(
        field: "added_count",
        value: Int64(addedCount)
      )
    }
    if alreadyExistsCount < 0 {
      throw OmniHubAgentActionValidationError.negativeField(
        field: "already_exists_count",
        value: Int64(alreadyExistsCount)
      )
    }
    if let transferredDirectory {
      try OmniHubAgentValidation.validateTextField(
        field: "transferred_directory",
        value: transferredDirectory,
        maxLength: 256,
        allowNewlines: false
      )
    }
    switch (state, success) {
    case (.succeeded, false), (.failed, true), (.expired, true), (.cancelled, true):
      throw OmniHubAgentActionValidationError.invalidStateResultCombination(
        state: state,
        success: success
      )
    default:
      break
    }
  }

  /// 从 JSON 数据解码并执行严格契约校验（对未知可选字段前向兼容）。
  public static func decodeAndValidate(from data: Data) throws -> Self {
    let decoded = try JSONDecoder().decode(Self.self, from: data)
    try decoded.validate()
    return decoded
  }
}

/// `[omnihub-action:ohact_xxx]` 共享标记的严格解析、提取与剥离工具。
public enum OmniHubAgentActionMarker {
  private static let prefixBytes = Array(OmniHubAgentActionContract.markerPrefix.utf8)
  private static let actionPrefixBytes = Array(OmniHubAgentActionContract.actionIDPrefix.utf8)

  /// 判断给定 `action_id` 是否满足 `ohact_[a-z0-9_]{1,58}` 规范。
  public static func isValidActionID(_ actionID: String) -> Bool {
    let bytes = Array(actionID.utf8)
    guard bytes.count >= OmniHubAgentActionContract.actionIDMinLength,
      bytes.count <= OmniHubAgentActionContract.actionIDMaxLength,
      bytes.starts(with: actionPrefixBytes)
    else {
      return false
    }
    let suffix = bytes.dropFirst(actionPrefixBytes.count)
    guard !suffix.isEmpty else { return false }
    return suffix.allSatisfy { byte in
      (byte >= 0x61 && byte <= 0x7A)
        || (byte >= 0x30 && byte <= 0x39)
        || byte == 0x5F
    }
  }

  /// 严格校验 `action_id`，不合法时抛出 `invalidActionID`。
  public static func validateActionID(_ actionID: String) throws {
    guard isValidActionID(actionID) else {
      throw OmniHubAgentActionValidationError.invalidActionID(actionID)
    }
  }

  /// 构造标准 `[omnihub-action:ohact_xxx]` 共享标记。
  public static func format(_ actionID: String) throws -> String {
    try validateActionID(actionID)
    return "\(OmniHubAgentActionContract.markerPrefix)\(actionID)"
      + "\(OmniHubAgentActionContract.markerSuffix)"
  }

  /// 严格解析完整独立的 `[omnihub-action:ohact_xxx]` 标记；拒绝首尾空白、额外字符与畸形 ID。
  public static func parse(_ rawMarker: String) throws -> String {
    guard rawMarker.hasPrefix(OmniHubAgentActionContract.markerPrefix),
      rawMarker.hasSuffix(OmniHubAgentActionContract.markerSuffix)
    else {
      throw OmniHubAgentActionValidationError.invalidMarker(rawMarker)
    }
    let start = rawMarker.index(
      rawMarker.startIndex,
      offsetBy: OmniHubAgentActionContract.markerPrefix.count
    )
    let end = rawMarker.index(
      rawMarker.endIndex,
      offsetBy: -OmniHubAgentActionContract.markerSuffix.count
    )
    guard start < end else {
      throw OmniHubAgentActionValidationError.invalidMarker(rawMarker)
    }
    let actionID = String(rawMarker[start..<end])
    guard isValidActionID(actionID) else {
      throw OmniHubAgentActionValidationError.invalidMarker(rawMarker)
    }
    return actionID
  }

  /// 从人类可读文本中严格提取所有合法的 `ohact_xxx` 动作 ID（按出现顺序）。
  public static func extractIDs(from text: String) -> [String] {
    findValidMarkerSpans(in: text).map(\.actionID)
  }

  /// 从人类可读文本中提取首个合法的 `ohact_xxx` 动作 ID。
  public static func extractFirstID(from text: String) -> String? {
    findValidMarkerSpans(in: text).first?.actionID
  }

  /// 从文本中剥离所有合法的 `[omnihub-action:ohact_xxx]` 标记，同时完整保留周围文本结构。
  public static func strip(from text: String) -> String {
    let spans = findValidMarkerSpans(in: text)
    guard !spans.isEmpty else { return text }

    var bytes = Array(text.utf8)
    for span in spans.reversed() {
      removeMarkerSpan(from: &bytes, start: span.start, end: span.end)
    }
    return String(decoding: bytes, as: UTF8.self)
  }

  private struct MarkerSpan {
    let start: Int
    let end: Int
    let actionID: String
  }

  private static func findValidMarkerSpans(in text: String) -> [MarkerSpan] {
    let bytes = Array(text.utf8)
    let totalCount = bytes.count
    var spans: [MarkerSpan] = []
    var index = 0

    while index < totalCount {
      if bytes[index...].starts(with: prefixBytes) {
        if index > 0 && bytes[index - 1] == 0x5B {
          index += 1
          continue
        }
        let idStart = index + prefixBytes.count
        let searchLimit = min(
          totalCount,
          idStart + OmniHubAgentActionContract.actionIDMaxLength + 1
        )
        var cursor = idStart
        var closedAt: Int?

        while cursor < searchLimit {
          if bytes[cursor] == 0x5B {
            break
          }
          if bytes[cursor] == 0x5D {
            closedAt = cursor
            break
          }
          cursor += 1
        }

        if let idEnd = closedAt {
          if idEnd + 1 < totalCount && (bytes[idEnd + 1] == 0x5D || bytes[idEnd + 1] == 0x28) {
            index += 1
            continue
          }
          let candidateID = String(decoding: bytes[idStart..<idEnd], as: UTF8.self)
          if isValidActionID(candidateID) {
            spans.append(MarkerSpan(start: index, end: idEnd + 1, actionID: candidateID))
            index = idEnd + 1
            continue
          }
        }
      }
      index += 1
    }

    return spans
  }

  private static func removeMarkerSpan(from bytes: inout [UInt8], start: Int, end: Int) {
    let lineStart = bytes[..<start].lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
    let lineEnd = bytes[end...].firstIndex(of: 0x0A) ?? bytes.count

    let onlyHWSBefore = bytes[lineStart..<start].allSatisfy(isHorizontalWhitespace)
    var afterSlice = bytes[end..<lineEnd]
    if afterSlice.last == 0x0D {
      afterSlice = afterSlice.dropLast()
    }
    let onlyHWSAfter = afterSlice.allSatisfy(isHorizontalWhitespace)

    if onlyHWSBefore && onlyHWSAfter {
      if lineEnd < bytes.count {
        var removeEnd = lineEnd + 1
        if lineStart == 0 {
          while let nlLen = leadingNewlineLength(bytes[removeEnd...]) {
            removeEnd += nlLen
          }
        } else if endsWithBlankLine(bytes[..<lineStart]),
          let nlLen = leadingNewlineLength(bytes[removeEnd...])
        {
          removeEnd += nlLen
        }
        bytes.removeSubrange(lineStart..<removeEnd)
      } else {
        var removeStart = lineStart
        while removeStart > 0 {
          if let nlLen = trailingNewlineLength(bytes[..<removeStart]) {
            removeStart -= nlLen
          } else if isLastLineOnlyHorizontalWhitespace(bytes[..<removeStart]) {
            let prevNL = bytes[..<removeStart].lastIndex(of: 0x0A).map { $0 + 1 } ?? 0
            removeStart = prevNL
          } else {
            break
          }
        }
        bytes.removeSubrange(removeStart..<bytes.count)
      }
      return
    }

    let hasContentBefore = !onlyHWSBefore
    let hasContentAfter = !onlyHWSAfter
    var removeStart = start
    var removeEnd = end

    if hasContentBefore && hasContentAfter {
      let hasWSBefore = start > lineStart && isHorizontalWhitespace(bytes[start - 1])
      let hasWSAfter = end < lineEnd && isHorizontalWhitespace(bytes[end])
      if hasWSBefore && hasWSAfter {
        while removeEnd < lineEnd && isHorizontalWhitespace(bytes[removeEnd]) {
          removeEnd += 1
        }
      }
    } else if hasContentBefore || hasContentAfter {
      while removeStart > lineStart && isHorizontalWhitespace(bytes[removeStart - 1]) {
        removeStart -= 1
      }
      while removeEnd < lineEnd && isHorizontalWhitespace(bytes[removeEnd]) {
        removeEnd += 1
      }
    }

    bytes.removeSubrange(removeStart..<removeEnd)
  }

  private static func isHorizontalWhitespace(_ byte: UInt8) -> Bool {
    byte == 0x20 || byte == 0x09
  }

  private static func leadingNewlineLength(_ slice: ArraySlice<UInt8>) -> Int? {
    if slice.starts(with: [0x0D, 0x0A]) {
      return 2
    }
    if slice.first == 0x0A {
      return 1
    }
    return nil
  }

  private static func trailingNewlineLength(_ slice: ArraySlice<UInt8>) -> Int? {
    if slice.count >= 2 && slice.suffix(2).elementsEqual([0x0D, 0x0A]) {
      return 2
    }
    if slice.last == 0x0A {
      return 1
    }
    return nil
  }

  private static func endsWithBlankLine(_ slice: ArraySlice<UInt8>) -> Bool {
    guard let firstLen = trailingNewlineLength(slice) else { return false }
    return trailingNewlineLength(slice.dropLast(firstLen)) != nil
  }

  private static func isLastLineOnlyHorizontalWhitespace(_ slice: ArraySlice<UInt8>) -> Bool {
    guard !slice.isEmpty else { return false }
    let lastStart = slice.lastIndex(of: 0x0A).map { $0 + 1 } ?? slice.startIndex
    let tail = slice[lastStart...]
    return !tail.isEmpty && tail.allSatisfy { isHorizontalWhitespace($0) || $0 == 0x0D }
  }
}

private enum OmniHubAgentValidation {
  static func validateSchemaVersion(_ version: Int) throws {
    guard version == OmniHubAgentActionContract.schemaVersion else {
      throw OmniHubAgentActionValidationError.unsupportedSchemaVersion(version)
    }
  }

  static func validateTextField(
    field: String,
    value: String,
    maxLength: Int,
    allowNewlines: Bool
  ) throws {
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw OmniHubAgentActionValidationError.emptyOrBlankField(field)
    }
    let scalarCount = value.unicodeScalars.count
    if scalarCount > maxLength {
      throw OmniHubAgentActionValidationError.fieldTooLong(
        field: field,
        max: maxLength,
        actual: scalarCount
      )
    }
    for scalar in value.unicodeScalars {
      if isControlScalar(scalar) && !(allowNewlines && scalar == "\n") {
        throw OmniHubAgentActionValidationError.invalidControlCharacter(field)
      }
    }
  }

  static func validateTokenField(
    field: String,
    value: String,
    minLength: Int,
    maxLength: Int
  ) throws {
    guard !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
      throw OmniHubAgentActionValidationError.emptyOrBlankField(field)
    }
    if value.unicodeScalars.contains(where: { CharacterSet.whitespacesAndNewlines.contains($0) }) {
      throw OmniHubAgentActionValidationError.unexpectedWhitespace(field)
    }
    if value.unicodeScalars.contains(where: isControlScalar) {
      throw OmniHubAgentActionValidationError.invalidControlCharacter(field)
    }
    let scalarCount = value.unicodeScalars.count
    if scalarCount < minLength {
      throw OmniHubAgentActionValidationError.fieldTooShort(
        field: field,
        min: minLength,
        actual: scalarCount
      )
    }
    if scalarCount > maxLength {
      throw OmniHubAgentActionValidationError.fieldTooLong(
        field: field,
        max: maxLength,
        actual: scalarCount
      )
    }
  }

  static func validateShareURL(field: String, rawURL: String) throws {
    try validateTokenField(field: field, value: rawURL, minLength: 1, maxLength: 2048)
    guard let components = URLComponents(string: rawURL),
      let scheme = components.scheme?.lowercased(),
      scheme == "http" || scheme == "https"
    else {
      throw OmniHubAgentActionValidationError.invalidURLField(
        field: field,
        reason: "仅支持 http 或 https 分享链接"
      )
    }
    guard let host = components.host, !host.isEmpty else {
      throw OmniHubAgentActionValidationError.invalidURLField(
        field: field,
        reason: "缺少主机名"
      )
    }
    if components.user != nil || components.password != nil {
      throw OmniHubAgentActionValidationError.invalidURLField(
        field: field,
        reason: "禁止内嵌账号凭据"
      )
    }
  }

  static func validateOfflineURL(field: String, rawURL: String) throws {
    try validateTokenField(field: field, value: rawURL, minLength: 1, maxLength: 4096)
    let lower = rawURL.lowercased()
    if lower.hasPrefix("magnet:?") || lower.hasPrefix("ed2k://") {
      return
    }
    if lower.hasPrefix("http://") || lower.hasPrefix("https://") {
      guard let components = URLComponents(string: rawURL),
        let host = components.host,
        !host.isEmpty
      else {
        throw OmniHubAgentActionValidationError.invalidURLField(
          field: field,
          reason: "缺少主机名"
        )
      }
      if components.user != nil || components.password != nil {
        throw OmniHubAgentActionValidationError.invalidURLField(
          field: field,
          reason: "禁止内嵌账号凭据"
        )
      }
      return
    }
    throw OmniHubAgentActionValidationError.invalidURLField(
      field: field,
      reason: "离线链接仅支持 magnet:?、ed2k:// 或 http(s)://"
    )
  }

  private static func isControlScalar(_ scalar: UnicodeScalar) -> Bool {
    let v = scalar.value
    return v < 0x20 || v == 0x7F || (v >= 0x80 && v <= 0x9F)
  }
}
