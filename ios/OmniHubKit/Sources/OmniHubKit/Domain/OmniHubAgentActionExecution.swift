import Foundation

/// Marked OmniHub 交互卡片的严格回调选择结果。
public enum OmniHubAgentCallbackSelection: Sendable, Equatable {
  /// 精确匹配当前卡片标记的确认指令（`confirm:<action_id>`）。
  case confirm(actionID: String)
  /// 精确匹配当前卡片标记的取消指令（`cancel:<action_id>`）。
  case cancel(actionID: String)

  /// 提取已校验的动作标识。
  public var actionID: String {
    switch self {
    case .confirm(let actionID), .cancel(let actionID):
      return actionID
    }
  }
}

/// OmniHub 交互回调选择解析错误。
public enum OmniHubAgentCallbackParseError: Error, Sendable, Equatable {
  /// 卡片本身的动作标识格式无效。
  case invalidExpectedActionID
  /// 回调响应缺少有效选择值或包含冲突选择值。
  case conflictingOrEmptySelection
  /// 回调值不符合 `confirm:<action_id>` 或 `cancel:<action_id>` 严格格式。
  case malformedSelection
  /// 回调值中的 `action_id` 与当前卡片标记不一致。
  case actionIDMismatch(expected: String, actual: String)
}

/// 严格解析并校验智能助手选择回调结果的工具。
public enum OmniHubAgentCallbackParser {
  private static let confirmPrefix = "confirm:"
  private static let cancelPrefix = "cancel:"

  /// 解析单个原始回调值并校验其精确匹配 `expectedActionID`。
  public static func parse(
    selectedValue: String,
    expectedActionID: String
  ) throws -> OmniHubAgentCallbackSelection {
    do {
      try OmniHubAgentActionMarker.validateActionID(expectedActionID)
    } catch {
      throw OmniHubAgentCallbackParseError.invalidExpectedActionID
    }

    guard !selectedValue.isEmpty else {
      throw OmniHubAgentCallbackParseError.malformedSelection
    }
    if selectedValue.unicodeScalars.contains(where: {
      CharacterSet.whitespacesAndNewlines.contains($0)
    }) {
      throw OmniHubAgentCallbackParseError.malformedSelection
    }

    let isConfirm: Bool
    let rawActionID: String
    if selectedValue.hasPrefix(confirmPrefix) {
      isConfirm = true
      rawActionID = String(selectedValue.dropFirst(confirmPrefix.count))
    } else if selectedValue.hasPrefix(cancelPrefix) {
      isConfirm = false
      rawActionID = String(selectedValue.dropFirst(cancelPrefix.count))
    } else {
      throw OmniHubAgentCallbackParseError.malformedSelection
    }

    guard OmniHubAgentActionMarker.isValidActionID(rawActionID) else {
      throw OmniHubAgentCallbackParseError.malformedSelection
    }
    guard rawActionID == expectedActionID else {
      throw OmniHubAgentCallbackParseError.actionIDMismatch(
        expected: expectedActionID,
        actual: rawActionID
      )
    }

    return isConfirm ? .confirm(actionID: rawActionID) : .cancel(actionID: rawActionID)
  }

  /// 从 `/message/agent/callback` 响应多字段中提取并校验一致的选择指令。
  public static func resolveAndParse(
    message: String?,
    feedbackSelectedValue: String?,
    choiceSelectionSelectedValue: String?,
    expectedActionID: String
  ) throws -> OmniHubAgentCallbackSelection {
    let nonEmptyValues = [message, feedbackSelectedValue, choiceSelectionSelectedValue].compactMap {
      value -> String? in
      guard let value, !value.isEmpty else { return nil }
      return value
    }
    guard let first = nonEmptyValues.first else {
      throw OmniHubAgentCallbackParseError.conflictingOrEmptySelection
    }
    guard nonEmptyValues.allSatisfy({ $0 == first }) else {
      throw OmniHubAgentCallbackParseError.conflictingOrEmptySelection
    }
    return try parse(selectedValue: first, expectedActionID: expectedActionID)
  }
}

/// 癫影积分校验结果。
public struct OmniHubAgentPointsCheck: Sendable, Equatable {
  /// 认领参数要求的预期解锁积分。
  public let requiredPoints: Int
  /// 刷新后的癫影账号当前可用积分。
  public let availablePoints: Int
  /// 癫影网关当前是否处于已认证状态。
  public let isAuthenticated: Bool
  /// 是否满足执行所需的积分要求。
  public let isSatisfied: Bool

  /// 初始化积分校验结果。
  public init(
    requiredPoints: Int,
    availablePoints: Int,
    isAuthenticated: Bool,
    isSatisfied: Bool
  ) {
    self.requiredPoints = requiredPoints
    self.availablePoints = availablePoints
    self.isAuthenticated = isAuthenticated
    self.isSatisfied = isSatisfied
  }
}

/// 认领校验与执行计划构建错误。
public enum OmniHubAgentClaimVerificationError: Error, Sendable, Equatable {
  /// 认领返回的 `action_id` 与预期动作不匹配。
  case actionIDMismatch(expected: String, actual: String)
  /// 认领返回的状态不是 `.claimed`。
  case invalidClaimState(OmniHubAgentActionState)
  /// 认领返回的动作已超出有效期。
  case claimExpired(expiresAt: Int64, nowUnixSeconds: Int64)
  /// 认领操作类型或目标网盘不受原生执行器支持。
  case unsupportedOperation(kind: OmniHubAgentOperationKind, target: OmniHubAgentOperationTarget)
  /// 认领中的目标目录分类与媒体类型不一致。
  case directoryKindMismatch(
    mediaType: OmniHubAgentMediaType,
    directoryKind: OmniHubAgentMediaType
  )
  /// 认领结果与卡片预加载详情的关键元数据不一致。
  case detailMismatch(String)
  /// 认领中的预期积分消耗为负数或超出卡片展示费用。
  case expectedCostMismatch(expected: Int, actual: Int)
  /// 需要消耗积分时癫影状态刷新失败，无法验证余额。
  case dian115StatusUnavailable(requiredPoints: Int)
  /// 需要消耗积分时癫影账号未登录。
  case dian115NotAuthenticated(requiredPoints: Int)
  /// 当前癫影积分不足以支付解锁消耗。
  case insufficientPoints(available: Int, required: Int)
  /// 分享链接格式或协议不安全。
  case invalidShareURL
  /// 既无有效 115 分享链接也无合法离线下载候选。
  case missingTransferTarget(droppedOfflineCount: Int)
}

/// 癫影积分余额校验器。
public enum OmniHubAgentPointsGuard {
  /// 根据所需积分、癫影账号状态与状态刷新结果评估是否允许继续解锁或执行。
  public static func evaluate(
    requiredPoints: Int,
    status: Dian115StatusResponse,
    statusCheckSucceeded: Bool
  ) -> Result<OmniHubAgentPointsCheck, OmniHubAgentClaimVerificationError> {
    guard requiredPoints >= 0 else {
      return .failure(.expectedCostMismatch(expected: 0, actual: requiredPoints))
    }
    if requiredPoints == 0 {
      return .success(
        OmniHubAgentPointsCheck(
          requiredPoints: 0,
          availablePoints: max(0, status.points),
          isAuthenticated: status.isAuthenticated,
          isSatisfied: true
        )
      )
    }
    guard statusCheckSucceeded else {
      return .failure(.dian115StatusUnavailable(requiredPoints: requiredPoints))
    }
    guard status.isAuthenticated else {
      return .failure(.dian115NotAuthenticated(requiredPoints: requiredPoints))
    }
    guard status.points >= requiredPoints else {
      return .failure(.insufficientPoints(available: status.points, required: requiredPoints))
    }
    return .success(
      OmniHubAgentPointsCheck(
        requiredPoints: requiredPoints,
        availablePoints: status.points,
        isAuthenticated: true,
        isSatisfied: true
      )
    )
  }
}

/// 115 转存方式与已验证目标参数。
public enum OmniHubAgentTransferMode: Sendable, Equatable {
  /// 115 分享链接转存（优先于离线链接）。
  case share(shareUrl: String, receiveCode: String?)
  /// 115 离线/磁力/电驴下载任务。
  case offline(magnetUrl: String, magnetUrls: [String])
}

/// 已规范化且可直接传入 `OmniHubStore.performPan115Transfer` 的转存参数。
public struct OmniHubAgentTransferParameters: Sendable, Equatable {
  /// 媒体类型字符串（`"movie"` 或 `"tv"`）。
  public let mediaType: String
  /// 目标网盘目录分类（`.movie` 或 `.tv`）。
  public let targetDirectoryKind: OmniHubAgentMediaType
  /// 映射后的本地 115 目标文件夹 CID。
  public let targetCid: String
  /// 脱敏且有界的目标目录展示名称（用于结果上报）。
  public let targetDirectoryName: String
  /// 已选定的转存渠道模式（分享或离线）。
  public let mode: OmniHubAgentTransferMode
  /// 离线链接收集阶段被防污染策略拦截的无效条目数。
  public let droppedOfflineCount: Int

  /// 便于调用 `OmniHubStore.performPan115Transfer` 的分享链接。
  public var shareUrl: String? {
    if case .share(let shareUrl, _) = mode {
      return shareUrl
    }
    return nil
  }

  /// 便于调用 `OmniHubStore.performPan115Transfer` 的提取码。
  public var receiveCode: String? {
    if case .share(_, let receiveCode) = mode {
      return receiveCode
    }
    return nil
  }

  /// 便于调用 `OmniHubStore.performPan115Transfer` 的首条离线链接。
  public var magnetUrl: String? {
    if case .offline(let magnetUrl, _) = mode {
      return magnetUrl
    }
    return nil
  }

  /// 便于调用 `OmniHubStore.performPan115Transfer` 的全量合法离线链接列表。
  public var magnetUrls: [String] {
    if case .offline(_, let magnetUrls) = mode {
      return magnetUrls
    }
    return []
  }

  /// 初始化转存参数模型。
  public init(
    mediaType: String,
    targetDirectoryKind: OmniHubAgentMediaType,
    targetCid: String,
    targetDirectoryName: String,
    mode: OmniHubAgentTransferMode,
    droppedOfflineCount: Int = 0
  ) {
    self.mediaType = mediaType
    self.targetDirectoryKind = targetDirectoryKind
    self.targetCid = targetCid
    self.targetDirectoryName = targetDirectoryName
    self.mode = mode
    self.droppedOfflineCount = droppedOfflineCount
  }
}

/// 便于调用 `OmniHubStore.unlockDian115Share` 的已验证解锁参数。
public struct OmniHubAgentUnlockParameters: Sendable, Equatable {
  /// 癫影分享 ID。
  public let shareId: String
  /// 可选源站资源 ID。
  public let resourceId: String?
  /// TMDB 媒体 ID。
  public let tmdbId: Int
  /// 媒体类型字符串（`"movie"` 或 `"tv"`）。
  public let mediaType: String
  /// 可选分季编号。
  public let season: Int?
  /// 预期消耗积分。
  public let expectedUnlockCost: Int

  /// 初始化解锁参数模型。
  public init(
    shareId: String,
    resourceId: String?,
    tmdbId: Int,
    mediaType: String,
    season: Int?,
    expectedUnlockCost: Int
  ) {
    self.shareId = shareId
    self.resourceId = resourceId
    self.tmdbId = tmdbId
    self.mediaType = mediaType
    self.season = season
    self.expectedUnlockCost = expectedUnlockCost
  }
}

/// 由已验证 `OmniHubAgentActionClaim` 推导出的纯领域执行决策与参数集合。
public struct OmniHubAgentExecutionPlan: Sendable, Equatable {
  /// 动作唯一标识。
  public let actionId: String
  /// 候选资源来源。
  public let source: OmniHubAgentCandidateSource
  /// 媒体类型。
  public let mediaType: OmniHubAgentMediaType
  /// 归并后的分季编号（优先取 `execution.season`，回退 `media.season`）。
  public let season: Int?
  /// 目标网盘目录分类。
  public let targetDirectoryKind: OmniHubAgentMediaType
  /// 映射后的本地 115 目标目录 CID。
  public let targetCid: String
  /// 脱敏后的目标目录展示名称。
  public let targetDirectoryName: String
  /// 分享或候选唯一标识。
  public let shareId: String
  /// 可选源站资源 ID。
  public let resourceId: String?
  /// 分享渠道类型标识。
  public let shareKind: String
  /// 预期消耗积分。
  public let expectedUnlockCost: Int
  /// 积分校验结果快照。
  public let pointsCheck: OmniHubAgentPointsCheck
  /// 是否需要先调用 `OmniHubStore.unlockDian115Share` 获取转存凭据。
  public let requiresUnlock: Bool
  /// 需要解锁时的参数；免解锁场景为 `nil`。
  public let unlockParameters: OmniHubAgentUnlockParameters?
  /// 若认领载荷已自带可转存参数，则预先构造好转存参数；需先解锁时为 `nil`。
  public let initialTransferParameters: OmniHubAgentTransferParameters?

  /// 校验认领响应并映射为可执行的纯领域请求计划。
  public static func make(
    from claim: OmniHubAgentActionClaim,
    expectedActionID: String,
    expectedDetail: OmniHubAgentAction? = nil,
    movieCid: String,
    tvCid: String,
    dian115Status: Dian115StatusResponse,
    statusCheckSucceeded: Bool,
    nowUnixSeconds: Int64
  ) throws -> OmniHubAgentExecutionPlan {
    try claim.validate()

    guard claim.actionId == expectedActionID else {
      throw OmniHubAgentClaimVerificationError.actionIDMismatch(
        expected: expectedActionID,
        actual: claim.actionId
      )
    }
    guard claim.state == .claimed else {
      throw OmniHubAgentClaimVerificationError.invalidClaimState(claim.state)
    }
    guard !claim.isExpired(nowUnixSeconds: nowUnixSeconds) else {
      throw OmniHubAgentClaimVerificationError.claimExpired(
        expiresAt: claim.expiresAt,
        nowUnixSeconds: nowUnixSeconds
      )
    }
    guard claim.operation.kind == .unlockAndTransfer, claim.operation.target == .pan115 else {
      throw OmniHubAgentClaimVerificationError.unsupportedOperation(
        kind: claim.operation.kind,
        target: claim.operation.target
      )
    }
    guard claim.operation.directoryKind == claim.media.mediaType else {
      throw OmniHubAgentClaimVerificationError.directoryKindMismatch(
        mediaType: claim.media.mediaType,
        directoryKind: claim.operation.directoryKind
      )
    }

    if let detail = expectedDetail {
      guard detail.actionId == claim.actionId else {
        throw OmniHubAgentClaimVerificationError.detailMismatch("action_id 不一致")
      }
      guard detail.media.tmdbId == claim.media.tmdbId else {
        throw OmniHubAgentClaimVerificationError.detailMismatch("tmdb_id 不一致")
      }
      guard detail.media.mediaType == claim.media.mediaType else {
        throw OmniHubAgentClaimVerificationError.detailMismatch("media_type 不一致")
      }
      guard detail.operation == claim.operation else {
        throw OmniHubAgentClaimVerificationError.detailMismatch("operation 不一致")
      }
      guard detail.candidate.source == claim.source else {
        throw OmniHubAgentClaimVerificationError.detailMismatch("source 不一致")
      }
      guard claim.execution.expectedUnlockCost <= detail.candidate.unlockCost else {
        throw OmniHubAgentClaimVerificationError.expectedCostMismatch(
          expected: detail.candidate.unlockCost,
          actual: claim.execution.expectedUnlockCost
        )
      }
    }

    let pointsCheck = try OmniHubAgentPointsGuard.evaluate(
      requiredPoints: claim.execution.expectedUnlockCost,
      status: dian115Status,
      statusCheckSucceeded: statusCheckSucceeded
    ).get()

    let targetDirectoryKind = claim.operation.directoryKind
    let targetCid = resolveTargetCid(
      directoryKind: targetDirectoryKind,
      movieCid: movieCid,
      tvCid: tvCid
    )
    let targetDirectoryName = formattedTargetDirectoryName(
      directoryKind: targetDirectoryKind,
      mediaTitle: claim.media.title
    )
    let resolvedSeason = claim.execution.season ?? claim.media.season

    let initialTransfer: OmniHubAgentTransferParameters?
    do {
      initialTransfer = try resolveTransferParameters(
        from: claim,
        unlockResult: nil,
        movieCid: movieCid,
        tvCid: tvCid
      )
    } catch OmniHubAgentClaimVerificationError.missingTransferTarget(let droppedCount) {
      if claim.source == .pansou {
        throw OmniHubAgentClaimVerificationError.missingTransferTarget(
          droppedOfflineCount: droppedCount
        )
      }
      initialTransfer = nil
    }

    let requiresUnlock = (claim.source == .dian115) && (initialTransfer == nil)
    let unlockParameters: OmniHubAgentUnlockParameters? =
      requiresUnlock
      ? OmniHubAgentUnlockParameters(
        shareId: claim.execution.shareId,
        resourceId: claim.execution.resourceId,
        tmdbId: Int(claim.media.tmdbId),
        mediaType: claim.media.mediaType.rawValue,
        season: resolvedSeason,
        expectedUnlockCost: claim.execution.expectedUnlockCost
      )
      : nil

    return OmniHubAgentExecutionPlan(
      actionId: claim.actionId,
      source: claim.source,
      mediaType: claim.media.mediaType,
      season: resolvedSeason,
      targetDirectoryKind: targetDirectoryKind,
      targetCid: targetCid,
      targetDirectoryName: targetDirectoryName,
      shareId: claim.execution.shareId,
      resourceId: claim.execution.resourceId,
      shareKind: claim.execution.shareKind,
      expectedUnlockCost: claim.execution.expectedUnlockCost,
      pointsCheck: pointsCheck,
      requiresUnlock: requiresUnlock,
      unlockParameters: unlockParameters,
      initialTransferParameters: initialTransfer
    )
  }

  /// 根据目标目录分类映射本地 115 CID，空白时安全回退默认 CID。
  public static func resolveTargetCid(
    directoryKind: OmniHubAgentMediaType,
    movieCid: String,
    tvCid: String
  ) -> String {
    let candidate =
      (directoryKind == .tv ? tvCid : movieCid)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    if !candidate.isEmpty {
      return candidate
    }
    return directoryKind == .tv ? Pan115Defaults.tvCid : Pan115Defaults.movieCid
  }

  /// 构造安全脱敏且符合结果契约长度边界的目标目录展示名。
  public static func formattedTargetDirectoryName(
    directoryKind: OmniHubAgentMediaType,
    mediaTitle: String
  ) -> String {
    let prefix = directoryKind == .tv ? "/剧集" : "/电影"
    let cleanTitle = OmniHubAgentActionRedactor.redact(
      mediaTitle,
      maxScalars: 200,
      allowNewlines: false
    )
    if cleanTitle.isEmpty {
      return prefix
    }
    let combined = "\(prefix)/\(cleanTitle)"
    return String(combined.unicodeScalars.prefix(256))
  }

  /// 将认领载荷与可选解锁结果合并为严格的分享或离线转存参数（分享优先于离线，并对离线列表防污染过滤）。
  public static func resolveTransferParameters(
    from claim: OmniHubAgentActionClaim,
    unlockResult: Dian115UnlockResult?,
    movieCid: String,
    tvCid: String
  ) throws -> OmniHubAgentTransferParameters {
    let targetDirectoryKind = claim.operation.directoryKind
    let targetCid = resolveTargetCid(
      directoryKind: targetDirectoryKind,
      movieCid: movieCid,
      tvCid: tvCid
    )
    let targetDirectoryName = formattedTargetDirectoryName(
      directoryKind: targetDirectoryKind,
      mediaTitle: claim.media.title
    )

    if let rawShareUrl = firstNonEmptyTrimmed([unlockResult?.shareUrl, claim.execution.shareUrl]) {
      guard isValidSafeShareURL(rawShareUrl) else {
        throw OmniHubAgentClaimVerificationError.invalidShareURL
      }
      let extractedCode = OfflineUrlValidator.extractReceiveCode(from: rawShareUrl)
      let resolvedReceiveCode = firstNonEmptyTrimmed([
        unlockResult?.receiveCode,
        claim.execution.receiveCode,
        extractedCode.isEmpty ? nil : extractedCode,
      ])
      return OmniHubAgentTransferParameters(
        mediaType: targetDirectoryKind.rawValue,
        targetDirectoryKind: targetDirectoryKind,
        targetCid: targetCid,
        targetDirectoryName: targetDirectoryName,
        mode: .share(shareUrl: rawShareUrl, receiveCode: resolvedReceiveCode),
        droppedOfflineCount: 0
      )
    }

    var rawOfflineCandidates: [String] = []
    if let unlockResult {
      rawOfflineCandidates.append(contentsOf: unlockResult.urls)
      if !unlockResult.magnetUrl.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
        rawOfflineCandidates.append(unlockResult.magnetUrl)
      }
    }
    let unlockReport = OfflineUrlValidator.collectOfflineUrls(
      magnetUrl: nil,
      magnetUrls: rawOfflineCandidates
    )
    if !unlockReport.validUrls.isEmpty {
      return OmniHubAgentTransferParameters(
        mediaType: targetDirectoryKind.rawValue,
        targetDirectoryKind: targetDirectoryKind,
        targetCid: targetCid,
        targetDirectoryName: targetDirectoryName,
        mode: .offline(
          magnetUrl: unlockReport.validUrls[0],
          magnetUrls: unlockReport.validUrls
        ),
        droppedOfflineCount: unlockReport.droppedCount
      )
    }

    let claimReport = OfflineUrlValidator.collectOfflineUrls(
      magnetUrl: nil,
      magnetUrls: claim.execution.offlineUrls
    )
    guard !claimReport.validUrls.isEmpty else {
      throw OmniHubAgentClaimVerificationError.missingTransferTarget(
        droppedOfflineCount: unlockReport.droppedCount + claimReport.droppedCount
      )
    }

    return OmniHubAgentTransferParameters(
      mediaType: targetDirectoryKind.rawValue,
      targetDirectoryKind: targetDirectoryKind,
      targetCid: targetCid,
      targetDirectoryName: targetDirectoryName,
      mode: .offline(
        magnetUrl: claimReport.validUrls[0],
        magnetUrls: claimReport.validUrls
      ),
      droppedOfflineCount: claimReport.droppedCount
    )
  }

  private static func firstNonEmptyTrimmed(_ values: [String?]) -> String? {
    for value in values {
      guard let value else { continue }
      let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
      if !trimmed.isEmpty {
        return trimmed
      }
    }
    return nil
  }

  private static func isValidSafeShareURL(_ rawURL: String) -> Bool {
    guard
      !rawURL.unicodeScalars.contains(where: {
        CharacterSet.whitespacesAndNewlines.contains($0)
      }),
      let components = URLComponents(string: rawURL),
      let scheme = components.scheme?.lowercased(),
      scheme == "http" || scheme == "https",
      let host = components.host,
      !host.isEmpty,
      components.user == nil,
      components.password == nil
    else {
      return false
    }
    return true
  }
}

/// 原生端动作执行的本地生命周期阶段（用于防止重复认领、重复扣分与重复转存）。
public enum OmniHubAgentExecutionPhase: String, Codable, Sendable, Equatable, CaseIterable {
  /// 尚未触发确认。
  case idle
  /// 等待用户完成 115 扫码登录（尚未认领动作）。
  case awaitingPan115Login
  /// 正在刷新癫影状态与前置条件检查（尚未认领动作）。
  case checkingPreconditions
  /// 前置条件不满足或登录被取消，允许用户重试（尚未认领动作）。
  case preconditionBlocked
  /// 正在调用认领接口（中断后需核查，禁止盲目重放）。
  case claiming
  /// 已成功认领并校验通过，准备进入解锁或转存。
  case claimed
  /// 正在调用癫影解锁接口（中断后可能已扣分）。
  case unlocking
  /// 癫影解锁触发 Turnstile 人机验证，保留已认领状态等待验证完成。
  case awaitingTurnstile
  /// 已完成解锁，准备执行 115 转存。
  case unlocked
  /// 正在执行 115 转存（中断后可能已写入远端）。
  case transferring
  /// 已得出执行结果但上报结果接口失败；仅允许重试上报结果与通知助手。
  case pendingResultRetry
  /// 正在向插件上报执行结果。
  case submittingResult
  /// 结果已成功上报插件，等待发送隐藏技术结果给助手。
  case pendingAgentNotification
  /// 动作执行并回传成功（终态）。
  case succeeded
  /// 动作执行失败或部分失败并已收口（终态）。
  case failed
  /// 用户主动取消（终态）。
  case cancelled
  /// 动作已过有效期（终态）。
  case expired
  /// 进程中断或网络结果不明确，为防止重复扣分或重复转存已安全锁定。
  case ambiguous

  /// 是否处于不可再自动发起新执行/认领的终态。
  public var isTerminal: Bool {
    switch self {
    case .succeeded, .failed, .cancelled, .expired, .ambiguous:
      return true
    default:
      return false
    }
  }

  /// 是否处于正在进行网络/异步执行中的状态。
  public var isInFlight: Bool {
    switch self {
    case .checkingPreconditions, .claiming, .unlocking, .transferring, .submittingResult:
      return true
    default:
      return false
    }
  }

  /// 是否允许首次发起或恢复认领（仅限从未发起有效认领的前置阶段）。
  public var allowsNewClaim: Bool {
    switch self {
    case .idle, .awaitingPan115Login, .checkingPreconditions, .preconditionBlocked:
      return true
    default:
      return false
    }
  }

  /// 是否允许在重试时仅重新提交结果（绝不重跑解锁或转存）。
  public var allowsResultRetryOnly: Bool {
    self == .pendingResultRetry
  }

  /// 应用冷重启恢复时将未完成的危险阶段收口为幂等安全状态，防止重复扣分或重复转存。
  public var normalizedAfterAppRestart: OmniHubAgentExecutionPhase {
    switch self {
    case .checkingPreconditions:
      return .preconditionBlocked
    case .claiming, .unlocking, .awaitingTurnstile, .unlocked, .transferring:
      return .ambiguous
    case .submittingResult:
      return .pendingResultRetry
    default:
      return self
    }
  }
}

/// 驱动原生执行状态机流转的纯领域事件。
public enum OmniHubAgentExecutionTransitionEvent: Sendable, Equatable {
  /// 请求 115 扫码登录。
  case requirePan115Login
  /// 开始前置检查。
  case beginPreconditionCheck
  /// 前置条件失败（可安全重试，未认领）。
  case blockPrecondition
  /// 开始一次性认领。
  case beginClaim
  /// 认领通过校验。
  case claimVerified
  /// 开始癫影解锁。
  case beginUnlock
  /// 需要 Cloudflare Turnstile 验证。
  case requireTurnstile
  /// 解锁完成。
  case unlockSucceeded
  /// 开始 115 转存。
  case beginTransfer
  /// 产出最终待上报结果（成功或失败）。
  case recordOutcomeReadyForSubmission
  /// 开始提交结果到插件接口。
  case beginResultSubmission
  /// 上报结果失败，保留安全重试状态。
  case resultSubmissionFailed
  /// 结果已上报成功，等待通知助手。
  case resultSubmittedPendingAgent
  /// 整个闭环完成（成功/失败）。
  case finishTerminal(success: Bool)
  /// 用户取消动作。
  case markCancelled
  /// 动作已过期。
  case markExpired
  /// 中断或歧义状态锁定。
  case markAmbiguous
}

/// 状态机非法流转错误。
public enum OmniHubAgentExecutionTransitionError: Error, Sendable, Equatable {
  /// 当前阶段不允许执行该目标事件，防止重入或重复扣分。
  case invalidTransition(
    from: OmniHubAgentExecutionPhase,
    event: OmniHubAgentExecutionTransitionEvent
  )
}

/// 原生动作执行纯领域状态机，强制拦截任何重复认领、重复解锁或重复转存迁移。
public enum OmniHubAgentExecutionStateMachine {
  /// 校验并返回下一个合法执行阶段。
  public static func transition(
    from current: OmniHubAgentExecutionPhase,
    event: OmniHubAgentExecutionTransitionEvent
  ) throws -> OmniHubAgentExecutionPhase {
    switch (current, event) {
    case (.idle, .requirePan115Login),
      (.awaitingPan115Login, .requirePan115Login),
      (.preconditionBlocked, .requirePan115Login),
      (.checkingPreconditions, .requirePan115Login):
      return .awaitingPan115Login

    case (.idle, .beginPreconditionCheck),
      (.awaitingPan115Login, .beginPreconditionCheck),
      (.preconditionBlocked, .beginPreconditionCheck):
      return .checkingPreconditions

    case (.checkingPreconditions, .blockPrecondition),
      (.claiming, .blockPrecondition):
      return .preconditionBlocked

    case (.idle, .beginClaim),
      (.awaitingPan115Login, .beginClaim),
      (.checkingPreconditions, .beginClaim),
      (.preconditionBlocked, .beginClaim):
      return .claiming

    case (.claiming, .claimVerified):
      return .claimed

    case (.claimed, .beginUnlock),
      (.awaitingTurnstile, .beginUnlock):
      return .unlocking

    case (.unlocking, .requireTurnstile):
      return .awaitingTurnstile

    case (.unlocking, .unlockSucceeded),
      (.awaitingTurnstile, .unlockSucceeded),
      (.claimed, .unlockSucceeded):
      return .unlocked

    case (.claimed, .beginTransfer),
      (.unlocked, .beginTransfer):
      return .transferring

    case (.claimed, .recordOutcomeReadyForSubmission),
      (.unlocking, .recordOutcomeReadyForSubmission),
      (.awaitingTurnstile, .recordOutcomeReadyForSubmission),
      (.unlocked, .recordOutcomeReadyForSubmission),
      (.transferring, .recordOutcomeReadyForSubmission),
      (.ambiguous, .recordOutcomeReadyForSubmission):
      return .pendingResultRetry

    case (.pendingResultRetry, .beginResultSubmission):
      return .submittingResult

    case (.submittingResult, .resultSubmissionFailed):
      return .pendingResultRetry

    case (.submittingResult, .resultSubmittedPendingAgent):
      return .pendingAgentNotification

    case (.pendingAgentNotification, .finishTerminal(let success)),
      (.submittingResult, .finishTerminal(let success)):
      return success ? .succeeded : .failed

    case (.idle, .markCancelled),
      (.awaitingPan115Login, .markCancelled),
      (.preconditionBlocked, .markCancelled):
      return .cancelled

    case (_, .markExpired) where !current.isTerminal:
      return .expired

    case (.claiming, .markAmbiguous),
      (.unlocking, .markAmbiguous),
      (.awaitingTurnstile, .markAmbiguous),
      (.unlocked, .markAmbiguous),
      (.transferring, .markAmbiguous):
      return .ambiguous

    default:
      throw OmniHubAgentExecutionTransitionError.invalidTransition(from: current, event: event)
    }
  }
}

/// 敏感凭据与原始链接脱敏器：确保结果报文、卡片状态与助手隐藏消息绝不泄露敏感信息。
public enum OmniHubAgentActionRedactor {
  private static let regexPatterns: [String] = [
    #"(?i)(?:https?|ftp)://\S+"#,
    #"(?i)magnet:\?\S+"#,
    #"(?i)ed2k://\S+"#,
    #"(?i)\b(?:115|115cdn|anxia)\.com/s/\S+"#,
    #"\bohclm_[A-Za-z0-9_]+\b"#,
    #"(?i)\bBearer\s+\S+"#,
    #"(?i)(?:authorization|cookie|set-cookie)\s*[:=]\s*[^\n]+"#,
    #"(?i)\b(?:UID|CID|SEID|KID|PHPSESSID)=[^;\s]+"#,
    #"(?i)(?:receive_code|code_pwd|password|pwd|pass|提取码|密码)\s*[:=：]\s*\S+"#,
    #"(?<![\w])/(?:Users|home|var|tmp|etc|opt|data|mnt|Volumes)/[^\s"'<>]+"#,
  ]

  /// 清洗文本中的敏感凭据、原始链接、令牌及控制字符，并截断到安全长度。
  public static func redact(
    _ raw: String,
    sensitiveLiterals: [String] = [],
    maxScalars: Int = 512,
    allowNewlines: Bool = true
  ) -> String {
    var text = raw

    for literal in sensitiveLiterals {
      let trimmed = literal.trimmingCharacters(in: .whitespacesAndNewlines)
      guard !trimmed.isEmpty else { continue }
      text = text.replacingOccurrences(of: trimmed, with: "[REDACTED]")
      if literal != trimmed {
        text = text.replacingOccurrences(of: literal, with: "[REDACTED]")
      }
    }

    for pattern in regexPatterns {
      if let regex = try? NSRegularExpression(pattern: pattern, options: []) {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        text = regex.stringByReplacingMatches(
          in: text,
          options: [],
          range: range,
          withTemplate: "[REDACTED]"
        )
      }
    }

    let cleanedScalars = text.unicodeScalars.filter { scalar in
      let value = scalar.value
      if value < 0x20 || value == 0x7F || (value >= 0x80 && value <= 0x9F) {
        return allowNewlines && scalar == "\n"
      }
      return true
    }
    text = String(String.UnicodeScalarView(cleanedScalars))

    if allowNewlines {
      let lines = text.components(separatedBy: .newlines).map { line in
        collapseHorizontalWhitespace(line).trimmingCharacters(in: .whitespaces)
      }
      text = lines.filter { !$0.isEmpty }.joined(separator: "\n")
    } else {
      text = collapseHorizontalWhitespace(text).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    guard maxScalars > 0 else { return "" }
    if text.unicodeScalars.count > maxScalars {
      text = String(text.unicodeScalars.prefix(maxScalars))
        .trimmingCharacters(in: .whitespacesAndNewlines)
    }
    return text
  }

  /// 清洗错误分类码或阶段标识，使其严格满足无空白 ASCII Token 契约。
  public static func sanitizeToken(_ raw: String, fallback: String) -> String {
    let lowered = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
    let allowedScalars = lowered.unicodeScalars.filter { scalar in
      (scalar.value >= 0x61 && scalar.value <= 0x7A)
        || (scalar.value >= 0x30 && scalar.value <= 0x39)
        || scalar == "_"
        || scalar == "-"
    }
    let token = String(String.UnicodeScalarView(allowedScalars).prefix(64))
    return token.isEmpty ? fallback : token
  }

  private static func collapseHorizontalWhitespace(_ input: String) -> String {
    var result = ""
    var previousWasSpace = false
    for scalar in input.unicodeScalars {
      if scalar == " " || scalar == "\t" {
        if !previousWasSpace {
          result.append(" ")
          previousWasSpace = true
        }
      } else {
        result.unicodeScalars.append(scalar)
        previousWasSpace = false
      }
    }
    return result
  }
}

/// 构造脱敏且符合契约边界的 `OmniHubAgentActionResult` 与助手隐藏技术结果文本。
public enum OmniHubAgentActionResultFormatter {
  /// 构造成功终态回传结果并执行契约校验。
  public static func makeSuccessResult(
    actionID: String,
    media: OmniHubAgentMedia,
    targetDirectoryName: String,
    addedCount: Int,
    alreadyExistsCount: Int,
    detailMessage: String? = nil,
    sensitiveLiterals: [String] = []
  ) throws -> OmniHubAgentActionResult {
    let safeDir = OmniHubAgentActionRedactor.redact(
      targetDirectoryName,
      sensitiveLiterals: sensitiveLiterals,
      maxScalars: 256,
      allowNewlines: false
    )
    let rawMessage: String
    if let detailMessage, !detailMessage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
      rawMessage = detailMessage
    } else {
      let dirLabel = media.mediaType == .tv ? "115 剧集目录" : "115 电影目录"
      rawMessage = "已完成《\(media.title)》转存至\(dirLabel)"
    }
    let safeMessage = nonEmptyRedactedMessage(
      rawMessage,
      fallback: "已完成 115 转存",
      sensitiveLiterals: sensitiveLiterals
    )

    let result = OmniHubAgentActionResult(
      schemaVersion: OmniHubAgentActionContract.schemaVersion,
      actionId: actionID,
      state: .succeeded,
      stage: "transfer",
      success: true,
      errorCategory: nil,
      message: safeMessage,
      addedCount: max(0, addedCount),
      alreadyExistsCount: max(0, alreadyExistsCount),
      transferredDirectory: safeDir.isEmpty ? nil : safeDir
    )
    try result.validate()
    return result
  }

  /// 构造失败或部分失败（如解锁成功但转存失败）回传结果并执行契约校验。
  public static func makeFailureResult(
    actionID: String,
    stage: String,
    errorCategory: String,
    detailMessage: String,
    unlockSucceeded: Bool,
    sensitiveLiterals: [String] = []
  ) throws -> OmniHubAgentActionResult {
    let safeStage = OmniHubAgentActionRedactor.sanitizeToken(stage, fallback: "execution")
    let safeCategory = OmniHubAgentActionRedactor.sanitizeToken(
      errorCategory,
      fallback: unlockSucceeded ? "unlock_succeeded_transfer_failed" : "execution_failed"
    )
    let redactedDetail = OmniHubAgentActionRedactor.redact(
      detailMessage,
      sensitiveLiterals: sensitiveLiterals,
      maxScalars: 380,
      allowNewlines: false
    )
    let combinedMessage: String
    if unlockSucceeded {
      let suffix = redactedDetail.isEmpty ? "115 转存未完成，请稍后前往网盘搜索页手动转存" : redactedDetail
      combinedMessage = "资源已解锁（凭据已缓存 24 小时），但转存失败：\(suffix)"
    } else {
      combinedMessage = redactedDetail.isEmpty ? "动作执行失败，未完成转存" : redactedDetail
    }
    let safeMessage = nonEmptyRedactedMessage(
      combinedMessage,
      fallback: "动作执行失败",
      sensitiveLiterals: sensitiveLiterals
    )

    let result = OmniHubAgentActionResult(
      schemaVersion: OmniHubAgentActionContract.schemaVersion,
      actionId: actionID,
      state: .failed,
      stage: safeStage,
      success: false,
      errorCategory: safeCategory,
      message: safeMessage,
      addedCount: 0,
      alreadyExistsCount: 0,
      transferredDirectory: nil
    )
    try result.validate()
    return result
  }

  /// 生成发送给智能助手的技术结果文本（配合 `echo_user: false`，绝不含任何分享链接、提取码、Claim Token、Cookie 或动作卡片标记）。
  public static func formatHiddenAgentMessage(
    result: OmniHubAgentActionResult,
    media: OmniHubAgentMedia,
    unlockSucceeded: Bool,
    sensitiveLiterals: [String] = []
  ) -> String {
    let safeTitle = OmniHubAgentActionRedactor.redact(
      media.title,
      sensitiveLiterals: sensitiveLiterals,
      maxScalars: 120,
      allowNewlines: false
    )
    var lines: [String] = [
      "[omnihub-action-result]",
      "action_id: \(result.actionId)",
      "state: \(result.state.rawValue)",
      "stage: \(result.stage)",
      "success: \(result.success ? "true" : "false")",
      "media: \(safeTitle.isEmpty ? "媒体资源" : safeTitle) (\(media.mediaType.rawValue))",
      "added_count: \(result.addedCount)",
      "already_exists_count: \(result.alreadyExistsCount)",
    ]
    if !result.success {
      lines.append("unlock_succeeded: \(unlockSucceeded ? "true" : "false")")
    }
    if let errorCategory = result.errorCategory, !errorCategory.isEmpty {
      lines.append("error_category: \(errorCategory)")
    }
    if let dir = result.transferredDirectory, !dir.isEmpty {
      let safeDir = OmniHubAgentActionRedactor.redact(
        dir,
        sensitiveLiterals: sensitiveLiterals,
        maxScalars: 256,
        allowNewlines: false
      )
      if !safeDir.isEmpty {
        lines.append("target_directory: \(safeDir)")
      }
    }
    let safeMessage = nonEmptyRedactedMessage(
      result.message,
      fallback: result.success ? "已完成转存" : "执行失败",
      sensitiveLiterals: sensitiveLiterals
    )
    lines.append("message: \(safeMessage)")
    lines.append("note: 客户端已完成原生处理，请勿再次认领或重复扣分，直接用自然语言向用户说明当前结果。")

    let joined = lines.joined(separator: "\n")
    // 防止误含动作卡片标记，避免再次渲染确认卡片。
    return OmniHubAgentActionMarker.strip(from: joined)
  }

  private static func nonEmptyRedactedMessage(
    _ raw: String,
    fallback: String,
    sensitiveLiterals: [String]
  ) -> String {
    let redacted = OmniHubAgentActionRedactor.redact(
      raw,
      sensitiveLiterals: sensitiveLiterals,
      maxScalars: 512,
      allowNewlines: true
    )
    return redacted.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? fallback : redacted
  }
}
