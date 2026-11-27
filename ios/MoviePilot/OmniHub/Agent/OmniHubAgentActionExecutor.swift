import Combine
import Foundation
import MoviePilotAPI
import MoviePilotSession
import OmniHubKit

/// 触发原生 115 扫码登录弹层的上下文目标。
struct OmniHubPendingPan115LoginTarget: Identifiable, Sendable, Equatable {
  /// 待恢复执行的动作标识。
  let actionID: String
  var id: String { actionID }
}

/// 触发癫影 Turnstile 人机验证弹层的上下文目标。
struct OmniHubPendingTurnstileTarget: Identifiable, Sendable, Equatable {
  /// 待继续解锁的动作标识。
  let actionID: String
  /// TMDB 媒体数字 ID。
  let tmdbId: Int?
  /// 媒体类型字符串（`"movie"` 或 `"tv"`）。
  let mediaType: String
  /// 分季编号（默认 0）。
  let season: Int

  var id: String { actionID }
}

/// 持久化到本地的动作执行恢复记录（严禁写入分享链接、提取码、Claim Token 或 Cookie）。
struct OmniHubAgentPersistedExecutionRecord: Codable, Sendable, Equatable {
  /// 动作唯一标识。
  let actionID: String
  /// 当前本地生命周期阶段。
  var phase: OmniHubAgentExecutionPhase
  /// 是否已经完成过癫影资源解锁（或命中有效解锁缓存）。
  var didUnlock: Bool
  /// 面向界面展示的脱敏状态文案。
  var statusMessage: String
  /// 可选标准化错误分类码。
  var errorCategory: String?
  /// 上报失败时留存的待重传脱敏结果对象。
  var pendingResult: OmniHubAgentActionResult?
  /// 待同步给助手的隐藏技术结果文本（不含任何凭据或原始链接）。
  var pendingAgentMessage: String?
  /// 最后更新 Unix 秒级时间戳。
  var updatedAt: Int64
}

/// 按 `NativeSession` 实例与用户隔离的持久化执行账本（用于重启恢复与防重放）。
@MainActor
private final class OmniHubAgentExecutionLedger {
  private static let suiteName = "com.moviepilot.omnihub.agent.execution.v1"
  private static let maxRecordCount = 100
  private static let retentionSeconds: Int64 = 7 * 24 * 60 * 60

  private let defaults: UserDefaults
  private let storageKey: String

  init(scope: NativeSessionScope) {
    self.defaults = UserDefaults(suiteName: Self.suiteName) ?? .standard
    self.storageKey =
      "omnihub.agent.execution.ledger.\(scope.instanceID.uuidString).\(scope.userID)"
  }

  /// 读取持久化记录，并在冷启动时将中断的执行中阶段收口为幂等安全状态。
  func loadAndNormalize(nowUnixSeconds: Int64) -> [String: OmniHubAgentPersistedExecutionRecord] {
    guard let data = defaults.data(forKey: storageKey),
      let decoded = try? JSONDecoder().decode(
        [String: OmniHubAgentPersistedExecutionRecord].self,
        from: data
      )
    else {
      return [:]
    }

    var normalized: [String: OmniHubAgentPersistedExecutionRecord] = [:]
    var changed = false

    for (actionID, var record) in decoded {
      guard OmniHubAgentActionMarker.isValidActionID(actionID) else {
        changed = true
        continue
      }
      let age = nowUnixSeconds - record.updatedAt
      if record.phase.isTerminal && age > Self.retentionSeconds {
        changed = true
        continue
      }
      let nextPhase = record.phase.normalizedAfterAppRestart
      if nextPhase != record.phase {
        record.phase = nextPhase
        record.updatedAt = nowUnixSeconds
        switch nextPhase {
        case .ambiguous:
          record.errorCategory = record.errorCategory ?? "ambiguous_execution_outcome"
          record.statusMessage =
            record.didUnlock
            ? "资源可能已解锁，但应用中断了转存；为防止重复扣分或重复转存已安全锁定，请核实 115 目录"
            : "上次动作执行在应用中断时未收到明确回执；为防止重复扣分或重复转存已安全锁定，请核实后再操作"
        case .pendingResultRetry:
          record.statusMessage = "上次结果同步中断，点击重试仅补报结果，不会重复扣分或转存"
        case .preconditionBlocked:
          record.statusMessage = "上次前置检查已中断，未消耗积分，可点击继续执行"
        default:
          break
        }
        changed = true
      }
      normalized[actionID] = record
    }

    if normalized.count > Self.maxRecordCount {
      normalized = trimRecords(normalized)
      changed = true
    }

    if changed {
      save(normalized)
    }
    return normalized
  }

  /// 原子持久化全量作用域账本。
  func save(_ records: [String: OmniHubAgentPersistedExecutionRecord]) {
    let trimmed = records.count > Self.maxRecordCount ? trimRecords(records) : records
    guard let data = try? JSONEncoder().encode(trimmed) else { return }
    defaults.set(data, forKey: storageKey)
  }

  private func trimRecords(
    _ records: [String: OmniHubAgentPersistedExecutionRecord]
  ) -> [String: OmniHubAgentPersistedExecutionRecord] {
    let sorted = records.values.sorted { lhs, rhs in
      if lhs.phase.isTerminal != rhs.phase.isTerminal {
        return !lhs.phase.isTerminal
      }
      return lhs.updatedAt > rhs.updatedAt
    }
    var kept: [String: OmniHubAgentPersistedExecutionRecord] = [:]
    for record in sorted.prefix(Self.maxRecordCount) {
      kept[record.actionID] = record
    }
    return kept
  }
}

/// 协调已确认 OmniHub 动作的一站式原生执行器：
/// 串联 115 登录续接、癫影积分校验、一次性认领、解锁、本地 CID 115 转存、有界结果上报与 `echo_user: false` 隐藏技术回执。
@MainActor
final class OmniHubAgentActionCoordinator: ObservableObject {
  let session: NativeSession
  let omniHubStore: OmniHubStore
  let actionClient: OmniHubAgentActionClient

  @Published private(set) var records: [String: OmniHubAgentPersistedExecutionRecord] = [:]
  @Published var pendingPan115LoginTarget: OmniHubPendingPan115LoginTarget?
  @Published var pendingTurnstileTarget: OmniHubPendingTurnstileTarget?

  /// 反馈提示条回调：`(isError, message)`。
  var onFeedback: ((Bool, String) -> Void)?
  /// 向智能助手发送隐藏技术结果（`echo_user: false`）的回调。
  var onSendHiddenTechnicalResult: ((String) -> Void)?

  private let ledger: OmniHubAgentExecutionLedger
  private var inFlightActionIDs: Set<String> = []
  private var inMemoryActions: [String: OmniHubAgentAction] = [:]
  private var inMemoryClaims: [String: OmniHubAgentActionClaim] = [:]
  private var inMemoryPlans: [String: OmniHubAgentExecutionPlan] = [:]
  private var inMemoryClaimTokens: [String: String] = [:]
  private var inMemoryDidUnlock: Set<String> = []
  private var activeTasks: [String: Task<Void, Never>] = [:]

  private var completedPan115LoginActionIDs: Set<String> = []
  private var lastPresentedPan115ActionID: String?

  private enum TurnstileResolution: Sendable {
    case token(String)
    case fallback
  }

  private var pendingTurnstileResolutions: [String: TurnstileResolution] = [:]
  private var lastPresentedTurnstileActionID: String?

  /// 初始化作用域绑定到当前 `NativeSession` 的动作执行协调器。
  init(session: NativeSession, omniHubStore: OmniHubStore = .shared) {
    self.session = session
    self.omniHubStore = omniHubStore
    self.actionClient = OmniHubAgentActionClient(session: session)
    self.ledger = OmniHubAgentExecutionLedger(scope: session.scope)
    self.records = ledger.loadAndNormalize(nowUnixSeconds: Self.nowUnixSeconds())
  }

  /// 读取指定动作当前本地执行记录。
  func record(for actionID: String) -> OmniHubAgentPersistedExecutionRecord? {
    records[actionID]
  }

  /// 判断当前动作是否已被锁定或正在执行，用于防止双击与重复确认。
  func isActionLockedForNewTrigger(actionID: String) -> Bool {
    if inFlightActionIDs.contains(actionID) {
      return true
    }
    guard let record = records[actionID] else {
      return false
    }
    return !record.phase.allowsNewClaim
  }

  /// 取消所有运行中的内存任务（会话登出或切服重置时调用）。
  func cancelActiveTasks() {
    for task in activeTasks.values {
      task.cancel()
    }
    activeTasks.removeAll()
    inFlightActionIDs.removeAll()
  }

  /// 缓存卡片加载到的安全动作详情。
  func cacheLoadedAction(_ action: OmniHubAgentAction) {
    inMemoryActions[action.actionId] = action
  }

  /// 依据服务端详情加载状态与本地持久化执行记录进行幂等对齐（绝不重复认领或重复转存）。
  func reconcileLoadedState(_ state: OmniHubAgentActionLoadState, for actionID: String) {
    switch state {
    case .ready(let action):
      inMemoryActions[actionID] = action

    case .expired(let action):
      if let action {
        inMemoryActions[actionID] = action
      }
      if let existing = records[actionID], existing.phase.allowsNewClaim {
        saveRecord(
          OmniHubAgentPersistedExecutionRecord(
            actionID: actionID,
            phase: .expired,
            didUnlock: existing.didUnlock,
            statusMessage: "该动作已超过有效期，未认领且未消耗积分",
            errorCategory: "action_expired",
            pendingResult: nil,
            pendingAgentMessage: nil,
            updatedAt: Self.nowUnixSeconds()
          )
        )
      }

    case .unavailable(_, let action):
      guard let action else { return }
      inMemoryActions[actionID] = action
      guard let existing = records[actionID] else { return }
      switch action.state {
      case .cancelled where existing.phase.allowsNewClaim:
        saveRecord(
          OmniHubAgentPersistedExecutionRecord(
            actionID: actionID,
            phase: .cancelled,
            didUnlock: existing.didUnlock,
            statusMessage: "该动作已取消",
            errorCategory: nil,
            pendingResult: nil,
            pendingAgentMessage: nil,
            updatedAt: Self.nowUnixSeconds()
          )
        )
      case .succeeded where existing.phase == .pendingResultRetry:
        if let agentMessage = existing.pendingAgentMessage {
          saveRecord(
            OmniHubAgentPersistedExecutionRecord(
              actionID: actionID,
              phase: .pendingAgentNotification,
              didUnlock: existing.didUnlock,
              statusMessage: "服务端已确认完成，点击重试即可同步助手摘要",
              errorCategory: nil,
              pendingResult: nil,
              pendingAgentMessage: agentMessage,
              updatedAt: Self.nowUnixSeconds()
            )
          )
        } else {
          saveRecord(
            OmniHubAgentPersistedExecutionRecord(
              actionID: actionID,
              phase: .succeeded,
              didUnlock: existing.didUnlock,
              statusMessage: existing.pendingResult?.message ?? "已完成转存",
              errorCategory: nil,
              pendingResult: nil,
              pendingAgentMessage: nil,
              updatedAt: Self.nowUnixSeconds()
            )
          )
        }
      default:
        break
      }

    case .loading, .error:
      break
    }
  }

  /// 标记本地取消状态（仅当动作尚未认领或进入执行时生效，绝不覆盖已认领记录）。
  func markCancelled(actionID: String) {
    guard records[actionID]?.phase.allowsNewClaim ?? true else { return }
    saveRecord(
      OmniHubAgentPersistedExecutionRecord(
        actionID: actionID,
        phase: .cancelled,
        didUnlock: false,
        statusMessage: "已取消该 115 转存操作",
        errorCategory: nil,
        pendingResult: nil,
        pendingAgentMessage: nil,
        updatedAt: Self.nowUnixSeconds()
      )
    )
  }

  /// 处理来自 Agent `/callback` 校验通过的 `confirm:<action_id>` 选择指令。
  func handleConfirmedCallback(actionID: String) async {
    guard !inFlightActionIDs.contains(actionID) else {
      emitFeedback(isError: false, message: "该动作正在处理中，请稍候。")
      return
    }
    if let existing = records[actionID], !existing.phase.allowsNewClaim {
      await retryOrResume(actionID: actionID)
      return
    }
    await executeConfirmedAction(actionID: actionID)
  }

  /// 卡片点击继续/重试按钮时按状态机路由：仅限安全恢复或补报结果，绝不重复认领、扣分或转存。
  func retryOrResume(actionID: String) async {
    guard !inFlightActionIDs.contains(actionID) else { return }
    let phase = records[actionID]?.phase ?? .idle
    switch phase {
    case .idle, .awaitingPan115Login, .preconditionBlocked:
      await executeConfirmedAction(actionID: actionID)
    case .pendingResultRetry:
      await retryPendingResultSubmission(actionID: actionID)
    case .pendingAgentNotification:
      await retryPendingAgentNotification(actionID: actionID)
    case .awaitingTurnstile:
      requestTurnstileVerification(for: actionID)
    case .ambiguous:
      await reportAmbiguousOutcome(actionID: actionID)
    case .checkingPreconditions, .claiming, .claimed, .unlocking, .unlocked, .transferring,
      .submittingResult, .succeeded, .failed, .cancelled, .expired:
      if let msg = records[actionID]?.statusMessage, !msg.isEmpty {
        emitFeedback(isError: phase == .failed || phase == .expired, message: msg)
      }
    }
  }

  /// 用户点击卡片内“扫码登录 115 并继续”时弹出原生 `One115QrLoginSheet`。
  func requestPan115Login(for actionID: String) {
    guard !inFlightActionIDs.contains(actionID) else { return }
    guard records[actionID]?.phase.allowsNewClaim ?? true else { return }
    savePhase(
      actionID: actionID,
      phase: .awaitingPan115Login,
      didUnlock: false,
      statusMessage: "请先完成 115 扫码登录，成功后将自动继续确认操作"
    )
    presentPan115LoginSheet(for: actionID)
  }

  /// 在 `One115QrLoginSheet.onLoginSuccess` 中同步登记登录完成并准备自动续接。
  func markPan115LoginSucceeded(for actionID: String) {
    completedPan115LoginActionIDs.insert(actionID)
    pendingPan115LoginTarget = nil
  }

  /// 在 `One115QrLoginSheet` 弹层完全关闭后触发自动续接或暂停提示（避免嵌套弹窗竞争）。
  func handlePan115LoginSheetDismissed() {
    guard let actionID = lastPresentedPan115ActionID else { return }
    lastPresentedPan115ActionID = nil
    omniHubStore.refreshPan115CredentialSnapshot()

    let didComplete = completedPan115LoginActionIDs.remove(actionID) != nil
    if didComplete || omniHubStore.pan115HasCookie {
      scheduleTrackedTask(for: actionID) { coordinator in
        await coordinator.executeConfirmedAction(actionID: actionID)
      }
      return
    }

    guard records[actionID]?.phase.allowsNewClaim ?? true else { return }
    let message = "未完成 115 扫码登录，已暂停执行，不会消耗积分"
    savePhase(
      actionID: actionID,
      phase: .preconditionBlocked,
      didUnlock: false,
      statusMessage: message
    )
    emitFeedback(isError: true, message: message)
  }

  /// 用户点击继续完成 Turnstile 验证时打开验证弹层（复用已认领凭据，不重复认领）。
  func requestTurnstileVerification(for actionID: String) {
    guard !inFlightActionIDs.contains(actionID) else { return }
    guard records[actionID]?.phase == .awaitingTurnstile else { return }
    guard let claim = inMemoryClaims[actionID] else {
      let message = "当前认领上下文已丢失，为防止重复扣分已安全锁定，请核实癫影记录"
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: .ambiguous,
          didUnlock: false,
          statusMessage: message,
          errorCategory: "ambiguous_execution_outcome",
          pendingResult: nil,
          pendingAgentMessage: nil,
          updatedAt: Self.nowUnixSeconds()
        )
      )
      emitFeedback(isError: true, message: message)
      return
    }
    presentTurnstileSheet(for: claim)
  }

  /// 在 `Dian115TurnstileVerifySheet` 获取 Token 时同步登记，等待弹层关闭后继续解锁。
  func markTurnstileTokenReceived(_ token: String, for actionID: String) {
    pendingTurnstileResolutions[actionID] = .token(token)
    pendingTurnstileTarget = nil
  }

  /// 在 `Dian115TurnstileVerifySheet` 兜底解锁成功时同步登记，等待弹层关闭后继续转存。
  func markTurnstileFallbackSucceeded(for actionID: String) {
    pendingTurnstileResolutions[actionID] = .fallback
    pendingTurnstileTarget = nil
  }

  /// 在 Turnstile 弹层完全关闭后继续执行或提示暂停（绝不重复认领）。
  func handleTurnstileSheetDismissed() {
    guard let actionID = lastPresentedTurnstileActionID else { return }
    lastPresentedTurnstileActionID = nil

    if let resolution = pendingTurnstileResolutions.removeValue(forKey: actionID) {
      scheduleTrackedTask(for: actionID) { coordinator in
        switch resolution {
        case .token(let token):
          await coordinator.resumeAfterTurnstile(
            actionID: actionID,
            turnstileToken: token,
            fallbackSucceeded: false
          )
        case .fallback:
          await coordinator.resumeAfterTurnstile(
            actionID: actionID,
            turnstileToken: nil,
            fallbackSucceeded: true
          )
        }
      }
      return
    }

    if records[actionID]?.phase == .awaitingTurnstile {
      let message = "已暂停：请完成 Cloudflare Turnstile 验证后继续（不会重复认领）"
      savePhase(
        actionID: actionID,
        phase: .awaitingTurnstile,
        didUnlock: false,
        statusMessage: message
      )
      emitFeedback(isError: true, message: message)
    }
  }

  // MARK: - 主执行管线

  private func executeConfirmedAction(actionID: String) async {
    guard !inFlightActionIDs.contains(actionID) else { return }
    let existingPhase = records[actionID]?.phase ?? .idle
    guard existingPhase.allowsNewClaim else { return }

    inFlightActionIDs.insert(actionID)
    defer { inFlightActionIDs.remove(actionID) }

    do {
      try session.checkActive()
    } catch {
      let message = "当前登录会话已失效，请重新登录后再确认执行"
      savePhase(
        actionID: actionID,
        phase: .preconditionBlocked,
        didUnlock: false,
        statusMessage: message
      )
      emitFeedback(isError: true, message: message)
      return
    }

    // 1. 115 Cookie 检查：缺失则先唤起原生扫码登录，登录成功后自动回到当前确认。
    omniHubStore.refreshPan115CredentialSnapshot()
    if !omniHubStore.pan115HasCookie {
      savePhase(
        actionID: actionID,
        phase: .awaitingPan115Login,
        didUnlock: false,
        statusMessage: "需要登录 115 网盘后继续执行，暂未认领或扣分"
      )
      presentPan115LoginSheet(for: actionID)
      emitFeedback(isError: false, message: "请先完成 115 扫码登录，登录成功后将自动继续转存。")
      return
    }

    // 2. 校验详情与癫影积分前置条件（认领之前完成，避免无意义消耗一次性认领）。
    savePhase(
      actionID: actionID,
      phase: .checkingPreconditions,
      didUnlock: false,
      statusMessage: "正在核对动作有效期与癫影积分…"
    )

    let detail: OmniHubAgentAction
    do {
      detail = try await loadOrUseCachedDetail(actionID: actionID)
    } catch let error as OmniHubAgentActionClientError {
      handlePreClaimDetailError(error, actionID: actionID)
      return
    } catch is CancellationError {
      return
    } catch {
      let message = "核对动作详情失败，尚未消耗积分，请稍后重试"
      savePhase(
        actionID: actionID,
        phase: .preconditionBlocked,
        didUnlock: false,
        statusMessage: message
      )
      emitFeedback(isError: true, message: message)
      return
    }

    let now = Self.nowUnixSeconds()
    if detail.state == .expired || detail.isExpired(nowUnixSeconds: now) {
      let message = "动作已超过有效期，未认领且未消耗积分，请重新检索"
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: .expired,
          didUnlock: false,
          statusMessage: message,
          errorCategory: "action_expired",
          pendingResult: nil,
          pendingAgentMessage: nil,
          updatedAt: now
        )
      )
      emitFeedback(isError: true, message: message)
      return
    }

    guard detail.state == .proposed else {
      let reason =
        switch actionClientStateReason(detail.state) {
        case let text?: text
        case nil: "动作当前不可执行"
        }
      let mappedPhase: OmniHubAgentExecutionPhase =
        switch detail.state {
        case .cancelled: .cancelled
        case .succeeded: .succeeded
        case .failed: .failed
        case .expired: .expired
        default: .ambiguous
        }
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: mappedPhase,
          didUnlock: false,
          statusMessage: reason,
          errorCategory: nil,
          pendingResult: nil,
          pendingAgentMessage: nil,
          updatedAt: now
        )
      )
      emitFeedback(isError: mappedPhase != .succeeded, message: reason)
      return
    }

    let statusSucceeded = await omniHubStore.refreshDian115Status()
    if case .failure(let guardError) = OmniHubAgentPointsGuard.evaluate(
      requiredPoints: detail.candidate.unlockCost,
      status: omniHubStore.dian115Status,
      statusCheckSucceeded: statusSucceeded
    ) {
      let message = describeVerificationError(guardError)
      savePhase(
        actionID: actionID,
        phase: .preconditionBlocked,
        didUnlock: false,
        statusMessage: message
      )
      emitFeedback(isError: true, message: message)
      return
    }

    // 3. 一次性认领动作（严格先落盘 .claiming，再发起网络请求）。
    savePhase(
      actionID: actionID,
      phase: .claiming,
      didUnlock: false,
      statusMessage: "正在向插件服务认领执行权…"
    )

    let claim: OmniHubAgentActionClaim
    do {
      claim = try await actionClient.claimAction(actionID: actionID)
    } catch let clientError as OmniHubAgentActionClientError {
      await handleClaimError(clientError, actionID: actionID)
      return
    } catch is CancellationError {
      return
    } catch {
      await handleClaimError(.networkError("认领动作网络异常"), actionID: actionID)
      return
    }

    inMemoryClaims[actionID] = claim
    inMemoryClaimTokens[actionID] = claim.claimToken

    // 4. 校验认领响应：action_id、state、expiry、owner/session 归属与目录路径、expected_unlock_cost。
    let executionPlan: OmniHubAgentExecutionPlan
    do {
      try session.checkActive()
      _ = omniHubStore.resolvePan115Cid(for: claim.operation.directoryKind)
      executionPlan = try OmniHubAgentExecutionPlan.make(
        from: claim,
        expectedActionID: actionID,
        expectedDetail: detail,
        movieCid: omniHubStore.movieCid,
        tvCid: omniHubStore.tvCid,
        dian115Status: omniHubStore.dian115Status,
        statusCheckSucceeded: statusSucceeded,
        nowUnixSeconds: Self.nowUnixSeconds()
      )
    } catch let verifyError as OmniHubAgentClaimVerificationError {
      let message = describeVerificationError(verifyError)
      await recordFailureAndSubmit(
        actionID: actionID,
        media: claim.media,
        stage: verifyErrorStage(verifyError),
        errorCategory: verifyErrorCategory(verifyError),
        detailMessage: message,
        unlockSucceeded: false,
        sensitiveLiterals: collectSensitiveLiterals(claim: claim, unlockResult: nil)
      )
      return
    } catch {
      await recordFailureAndSubmit(
        actionID: actionID,
        media: claim.media,
        stage: "validation",
        errorCategory: "claim_verification_failed",
        detailMessage: "认领参数或会话归属校验未通过，已中止执行",
        unlockSucceeded: false,
        sensitiveLiterals: collectSensitiveLiterals(claim: claim, unlockResult: nil)
      )
      return
    }

    savePhase(
      actionID: actionID,
      phase: .claimed,
      didUnlock: false,
      statusMessage: "已认领动作，正在执行下一步…"
    )
    inMemoryPlans[actionID] = executionPlan

    await executeAfterClaim(
      claim: claim,
      plan: executionPlan,
      turnstileToken: nil,
      fallbackUnlockSucceeded: false
    )
  }

  private func resumeAfterTurnstile(
    actionID: String,
    turnstileToken: String?,
    fallbackSucceeded: Bool
  ) async {
    guard !inFlightActionIDs.contains(actionID) else { return }
    guard records[actionID]?.phase == .awaitingTurnstile,
      let claim = inMemoryClaims[actionID]
    else {
      return
    }

    inFlightActionIDs.insert(actionID)
    defer { inFlightActionIDs.remove(actionID) }

    do {
      try session.checkActive()
      guard !claim.isExpired(nowUnixSeconds: Self.nowUnixSeconds()) else {
        throw OmniHubAgentClaimVerificationError.claimExpired(
          expiresAt: claim.expiresAt,
          nowUnixSeconds: Self.nowUnixSeconds()
        )
      }
      _ = omniHubStore.resolvePan115Cid(for: claim.operation.directoryKind)
      let plan: OmniHubAgentExecutionPlan
      if let cachedPlan = inMemoryPlans[actionID] {
        plan = cachedPlan
      } else {
        plan = try OmniHubAgentExecutionPlan.make(
          from: claim,
          expectedActionID: actionID,
          expectedDetail: inMemoryActions[actionID],
          movieCid: omniHubStore.movieCid,
          tvCid: omniHubStore.tvCid,
          dian115Status: omniHubStore.dian115Status,
          statusCheckSucceeded: true,
          nowUnixSeconds: Self.nowUnixSeconds()
        )
      }
      await executeAfterClaim(
        claim: claim,
        plan: plan,
        turnstileToken: turnstileToken,
        fallbackUnlockSucceeded: fallbackSucceeded
      )
    } catch let verifyError as OmniHubAgentClaimVerificationError {
      let message = describeVerificationError(verifyError)
      await recordFailureAndSubmit(
        actionID: actionID,
        media: claim.media,
        stage: verifyErrorStage(verifyError),
        errorCategory: verifyErrorCategory(verifyError),
        detailMessage: message,
        unlockSucceeded: false,
        sensitiveLiterals: collectSensitiveLiterals(claim: claim, unlockResult: nil)
      )
    } catch {
      await recordFailureAndSubmit(
        actionID: actionID,
        media: claim.media,
        stage: "unlock",
        errorCategory: "turnstile_resume_failed",
        detailMessage: "人机验证后会话或认领状态失效，已中止执行",
        unlockSucceeded: false,
        sensitiveLiterals: collectSensitiveLiterals(claim: claim, unlockResult: nil)
      )
    }
  }

  private func executeAfterClaim(
    claim: OmniHubAgentActionClaim,
    plan: OmniHubAgentExecutionPlan,
    turnstileToken: String?,
    fallbackUnlockSucceeded: Bool
  ) async {
    let actionID = claim.actionId
    var unlockResult: Dian115UnlockResult?
    var didUnlock = inMemoryDidUnlock.contains(actionID)

    // 5. 解锁阶段（仅癫影且未直接携带可转存链接时执行；优先复用 24h 本地解锁缓存）。
    if plan.requiresUnlock, let unlockParams = plan.unlockParameters {
      if let cached = omniHubStore.cachedUnlockResult(for: unlockParams.shareId),
        cached.hasValidLink
      {
        unlockResult = cached
        didUnlock = true
        inMemoryDidUnlock.insert(actionID)
        savePhase(
          actionID: actionID,
          phase: .unlocked,
          didUnlock: true,
          statusMessage: "已命中 24 小时解锁缓存，准备转存到 115…"
        )
      } else if fallbackUnlockSucceeded {
        _ = try? await omniHubStore.dian115Client.mediaShares(
          tmdbId: unlockParams.tmdbId,
          mediaType: unlockParams.mediaType,
          season: unlockParams.season
        )
        await omniHubStore.notifyUnlockCacheUpdated()
        if let refreshedCache = omniHubStore.cachedUnlockResult(for: unlockParams.shareId),
          refreshedCache.hasValidLink
        {
          unlockResult = refreshedCache
          didUnlock = true
          inMemoryDidUnlock.insert(actionID)
          savePhase(
            actionID: actionID,
            phase: .unlocked,
            didUnlock: true,
            statusMessage: "验证后已获取解锁凭据，准备转存到 115…"
          )
        }
      }

      if unlockResult == nil {
        savePhase(
          actionID: actionID,
          phase: .unlocking,
          didUnlock: didUnlock,
          statusMessage: "正在解锁癫影 115 资源…"
        )
        do {
          let fetchedUnlock = try await omniHubStore.unlockDian115Share(
            shareId: unlockParams.shareId,
            resourceId: unlockParams.resourceId,
            turnstileToken: turnstileToken,
            tmdbId: unlockParams.tmdbId,
            mediaType: unlockParams.mediaType,
            season: unlockParams.season
          )
          unlockResult = fetchedUnlock
          didUnlock = true
          inMemoryDidUnlock.insert(actionID)
          savePhase(
            actionID: actionID,
            phase: .unlocked,
            didUnlock: true,
            statusMessage: "资源解锁成功，正在准备转存到 115 网盘…"
          )
        } catch Dian115Error.turnstileRequired {
          savePhase(
            actionID: actionID,
            phase: .awaitingTurnstile,
            didUnlock: false,
            statusMessage: "需要完成 Cloudflare Turnstile 人机验证后继续（不会重复认领）"
          )
          presentTurnstileSheet(for: claim)
          emitFeedback(isError: false, message: "需要完成人机验证以继续解锁资源。")
          return
        } catch {
          let detail = omniHubStore.humanReadableError(error)
          await recordFailureAndSubmit(
            actionID: actionID,
            media: claim.media,
            stage: "unlock",
            errorCategory: categorizeUnlockError(error),
            detailMessage: detail,
            unlockSucceeded: false,
            sensitiveLiterals: collectSensitiveLiterals(claim: claim, unlockResult: nil)
          )
          return
        }
      }
    }

    // 6. 解析最终转存参数（分享优先于离线，合并本地电影/剧集 CID）。
    let transferParams: OmniHubAgentTransferParameters
    do {
      _ = omniHubStore.resolvePan115Cid(for: claim.operation.directoryKind)
      transferParams = try OmniHubAgentExecutionPlan.resolveTransferParameters(
        from: claim,
        unlockResult: unlockResult,
        movieCid: omniHubStore.movieCid,
        tvCid: omniHubStore.tvCid
      )
    } catch let verifyError as OmniHubAgentClaimVerificationError {
      let detail = describeVerificationError(verifyError)
      await recordFailureAndSubmit(
        actionID: actionID,
        media: claim.media,
        stage: "transfer",
        errorCategory: didUnlock ? "unlock_succeeded_missing_target" : "missing_transfer_target",
        detailMessage: detail,
        unlockSucceeded: didUnlock,
        sensitiveLiterals: collectSensitiveLiterals(claim: claim, unlockResult: unlockResult)
      )
      return
    } catch {
      await recordFailureAndSubmit(
        actionID: actionID,
        media: claim.media,
        stage: "transfer",
        errorCategory: didUnlock ? "unlock_succeeded_missing_target" : "missing_transfer_target",
        detailMessage: "未能提取有效的 115 分享或离线链接",
        unlockSucceeded: didUnlock,
        sensitiveLiterals: collectSensitiveLiterals(claim: claim, unlockResult: unlockResult)
      )
      return
    }

    // 7. 复用既有 `OmniHubStore.performPan115Transfer` 执行转存，严禁编写第二套转存实现。
    savePhase(
      actionID: actionID,
      phase: .transferring,
      didUnlock: didUnlock,
      statusMessage: "正在转存至 \(transferParams.targetDirectoryName)…"
    )

    let sensitiveLiterals = collectSensitiveLiterals(claim: claim, unlockResult: unlockResult)

    do {
      let transferResult = try await omniHubStore.performPan115Transfer(
        mediaType: transferParams.mediaType,
        cidOverride: transferParams.targetCid,
        shareItem: nil,
        shareUrl: transferParams.shareUrl,
        receiveCode: transferParams.receiveCode,
        magnetUrl: transferParams.magnetUrl,
        magnetUrls: transferParams.magnetUrls
      )

      if transferResult.success {
        let successResult = try OmniHubAgentActionResultFormatter.makeSuccessResult(
          actionID: actionID,
          media: claim.media,
          targetDirectoryName: transferParams.targetDirectoryName,
          addedCount: transferResult.addedCount,
          alreadyExistsCount: transferResult.alreadyExistsCount,
          detailMessage: transferResult.message,
          sensitiveLiterals: sensitiveLiterals
        )
        let agentMessage = OmniHubAgentActionResultFormatter.formatHiddenAgentMessage(
          result: successResult,
          media: claim.media,
          unlockSucceeded: didUnlock,
          sensitiveLiterals: sensitiveLiterals
        )
        await submitResultAndNotify(
          actionID: actionID,
          media: claim.media,
          result: successResult,
          agentMessage: agentMessage,
          didUnlock: didUnlock
        )
      } else {
        let failDetail =
          transferResult.message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
          ? "115 网盘未返回成功状态"
          : transferResult.message
        await recordFailureAndSubmit(
          actionID: actionID,
          media: claim.media,
          stage: "transfer",
          errorCategory: didUnlock ? "unlock_succeeded_transfer_failed" : "transfer_failed",
          detailMessage: failDetail,
          unlockSucceeded: didUnlock,
          sensitiveLiterals: sensitiveLiterals
        )
      }
    } catch {
      let detail = omniHubStore.humanReadableError(error)
      await recordFailureAndSubmit(
        actionID: actionID,
        media: claim.media,
        stage: "transfer",
        errorCategory: categorizeTransferError(error, unlockSucceeded: didUnlock),
        detailMessage: detail,
        unlockSucceeded: didUnlock,
        sensitiveLiterals: sensitiveLiterals
      )
    }
  }

  // MARK: - 结果上报与重试安全恢复

  private func recordFailureAndSubmit(
    actionID: String,
    media: OmniHubAgentMedia,
    stage: String,
    errorCategory: String,
    detailMessage: String,
    unlockSucceeded: Bool,
    sensitiveLiterals: [String]
  ) async {
    let result: OmniHubAgentActionResult
    do {
      result = try OmniHubAgentActionResultFormatter.makeFailureResult(
        actionID: actionID,
        stage: stage,
        errorCategory: errorCategory,
        detailMessage: detailMessage,
        unlockSucceeded: unlockSucceeded,
        sensitiveLiterals: sensitiveLiterals
      )
    } catch {
      let fallback = OmniHubAgentActionResult(
        actionId: actionID,
        state: .failed,
        stage: "execution",
        success: false,
        errorCategory: unlockSucceeded ? "unlock_succeeded_transfer_failed" : "execution_failed",
        message: unlockSucceeded ? "资源已解锁，但转存失败" : "动作执行失败",
        addedCount: 0,
        alreadyExistsCount: 0,
        transferredDirectory: nil
      )
      let agentMessage = OmniHubAgentActionResultFormatter.formatHiddenAgentMessage(
        result: fallback,
        media: media,
        unlockSucceeded: unlockSucceeded,
        sensitiveLiterals: sensitiveLiterals
      )
      await submitResultAndNotify(
        actionID: actionID,
        media: media,
        result: fallback,
        agentMessage: agentMessage,
        didUnlock: unlockSucceeded
      )
      return
    }

    let agentMessage = OmniHubAgentActionResultFormatter.formatHiddenAgentMessage(
      result: result,
      media: media,
      unlockSucceeded: unlockSucceeded,
      sensitiveLiterals: sensitiveLiterals
    )
    await submitResultAndNotify(
      actionID: actionID,
      media: media,
      result: result,
      agentMessage: agentMessage,
      didUnlock: unlockSucceeded
    )
  }

  private func submitResultAndNotify(
    actionID: String,
    media: OmniHubAgentMedia?,
    result: OmniHubAgentActionResult,
    agentMessage: String,
    didUnlock: Bool
  ) async {
    // 1. 在提交前先将待补报结果写入本地账本：若提交失败或重启，重试绝不重跑解锁或转存。
    saveRecord(
      OmniHubAgentPersistedExecutionRecord(
        actionID: actionID,
        phase: .submittingResult,
        didUnlock: didUnlock,
        statusMessage: "正在向插件同步执行结果…",
        errorCategory: result.errorCategory,
        pendingResult: result,
        pendingAgentMessage: agentMessage,
        updatedAt: Self.nowUnixSeconds()
      )
    )

    do {
      let submitted = try await actionClient.submitResult(
        actionID: actionID,
        result: result,
        claimToken: inMemoryClaimTokens[actionID]
      )
      completeResultSubmission(
        actionID: actionID,
        submittedResult: submitted,
        agentMessage: agentMessage,
        didUnlock: didUnlock
      )
    } catch let clientError as OmniHubAgentActionClientError {
      await handleSubmitResultError(
        clientError,
        actionID: actionID,
        localResult: result,
        agentMessage: agentMessage,
        didUnlock: didUnlock,
        media: media
      )
    } catch is CancellationError {
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: .pendingResultRetry,
          didUnlock: didUnlock,
          statusMessage: "同步执行结果被取消；点击重试仅补报结果，不会重复扣分或转存",
          errorCategory: result.errorCategory,
          pendingResult: result,
          pendingAgentMessage: agentMessage,
          updatedAt: Self.nowUnixSeconds()
        )
      )
    } catch {
      let message = "结果同步失败；点击重试仅补报结果，不会重复扣分或转存"
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: .pendingResultRetry,
          didUnlock: didUnlock,
          statusMessage: message,
          errorCategory: result.errorCategory,
          pendingResult: result,
          pendingAgentMessage: agentMessage,
          updatedAt: Self.nowUnixSeconds()
        )
      )
      emitFeedback(isError: true, message: message)
    }
  }

  private func retryPendingResultSubmission(actionID: String) async {
    guard !inFlightActionIDs.contains(actionID) else { return }
    guard let existing = records[actionID], existing.phase == .pendingResultRetry,
      let pendingResult = existing.pendingResult
    else {
      return
    }
    inFlightActionIDs.insert(actionID)
    defer { inFlightActionIDs.remove(actionID) }

    let fallbackAgentMessage =
      existing.pendingAgentMessage
      ?? "[omnihub-action-result]\naction_id: \(actionID)\nstate: \(pendingResult.state.rawValue)\n"
      + "stage: \(pendingResult.stage)\nsuccess: \(pendingResult.success ? "true" : "false")\n"
      + "message: \(pendingResult.message)"

    await submitResultAndNotify(
      actionID: actionID,
      media: inMemoryActions[actionID]?.media ?? inMemoryClaims[actionID]?.media,
      result: pendingResult,
      agentMessage: fallbackAgentMessage,
      didUnlock: existing.didUnlock
    )
  }

  private func retryPendingAgentNotification(actionID: String) async {
    guard !inFlightActionIDs.contains(actionID) else { return }
    guard let existing = records[actionID], existing.phase == .pendingAgentNotification else {
      return
    }
    inFlightActionIDs.insert(actionID)
    defer { inFlightActionIDs.remove(actionID) }

    let wasSuccess =
      existing.errorCategory == nil
      && (existing.pendingAgentMessage?.contains("success: true") ?? true)
    if let pendingAgentMessage = existing.pendingAgentMessage, let onSendHiddenTechnicalResult {
      onSendHiddenTechnicalResult(pendingAgentMessage)
    }
    saveRecord(
      OmniHubAgentPersistedExecutionRecord(
        actionID: actionID,
        phase: wasSuccess ? .succeeded : .failed,
        didUnlock: existing.didUnlock,
        statusMessage: existing.statusMessage,
        errorCategory: existing.errorCategory,
        pendingResult: nil,
        pendingAgentMessage: nil,
        updatedAt: Self.nowUnixSeconds()
      )
    )
    emitFeedback(isError: !wasSuccess, message: existing.statusMessage)
  }

  private func reportAmbiguousOutcome(actionID: String) async {
    guard !inFlightActionIDs.contains(actionID) else { return }
    guard let existing = records[actionID], existing.phase == .ambiguous else { return }

    inFlightActionIDs.insert(actionID)
    defer { inFlightActionIDs.remove(actionID) }

    do {
      let detail = try await actionClient.fetchActionDetail(actionID: actionID)
      inMemoryActions[actionID] = detail
      if detail.state == .succeeded || detail.state == .failed || detail.state == .cancelled
        || detail.state == .expired
      {
        let mappedPhase: OmniHubAgentExecutionPhase =
          switch detail.state {
          case .succeeded: .succeeded
          case .failed: .failed
          case .cancelled: .cancelled
          case .expired: .expired
          default: .ambiguous
          }
        let msg = actionClientStateReason(detail.state) ?? existing.statusMessage
        saveRecord(
          OmniHubAgentPersistedExecutionRecord(
            actionID: actionID,
            phase: mappedPhase,
            didUnlock: existing.didUnlock,
            statusMessage: msg,
            errorCategory: existing.errorCategory,
            pendingResult: nil,
            pendingAgentMessage: nil,
            updatedAt: Self.nowUnixSeconds()
          )
        )
        emitFeedback(isError: mappedPhase != .succeeded, message: msg)
        return
      }

      if detail.state == .claimed || detail.state == .executing {
        await recordFailureAndSubmit(
          actionID: actionID,
          media: detail.media,
          stage: existing.didUnlock ? "transfer" : "unlock",
          errorCategory: "ambiguous_execution_outcome",
          detailMessage: existing.statusMessage,
          unlockSucceeded: existing.didUnlock,
          sensitiveLiterals: []
        )
      }
    } catch {
      emitFeedback(isError: true, message: existing.statusMessage)
    }
  }

  private func completeResultSubmission(
    actionID: String,
    submittedResult: OmniHubAgentActionResult,
    agentMessage: String,
    didUnlock: Bool
  ) {
    inMemoryClaims.removeValue(forKey: actionID)
    inMemoryPlans.removeValue(forKey: actionID)
    inMemoryClaimTokens.removeValue(forKey: actionID)

    saveRecord(
      OmniHubAgentPersistedExecutionRecord(
        actionID: actionID,
        phase: .pendingAgentNotification,
        didUnlock: didUnlock,
        statusMessage: submittedResult.message,
        errorCategory: submittedResult.errorCategory,
        pendingResult: nil,
        pendingAgentMessage: agentMessage,
        updatedAt: Self.nowUnixSeconds()
      )
    )

    if let onSendHiddenTechnicalResult {
      onSendHiddenTechnicalResult(agentMessage)
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: submittedResult.success ? .succeeded : .failed,
          didUnlock: didUnlock,
          statusMessage: submittedResult.message,
          errorCategory: submittedResult.errorCategory,
          pendingResult: nil,
          pendingAgentMessage: nil,
          updatedAt: Self.nowUnixSeconds()
        )
      )
    }

    emitFeedback(isError: !submittedResult.success, message: submittedResult.message)
  }

  private func handleSubmitResultError(
    _ clientError: OmniHubAgentActionClientError,
    actionID: String,
    localResult: OmniHubAgentActionResult,
    agentMessage: String,
    didUnlock: Bool,
    media: OmniHubAgentMedia?
  ) async {
    switch clientError {
    case .conflict, .expired, .notFoundOrForbidden:
      if let remote = try? await actionClient.fetchActionDetail(actionID: actionID) {
        inMemoryActions[actionID] = remote
        if remote.state == localResult.state {
          completeResultSubmission(
            actionID: actionID,
            submittedResult: localResult,
            agentMessage: agentMessage,
            didUnlock: didUnlock
          )
          return
        }
        if remote.state == .expired || remote.state == .cancelled || remote.state == .succeeded
          || remote.state == .failed
        {
          let reconciledPhase: OmniHubAgentExecutionPhase =
            switch remote.state {
            case .succeeded: .succeeded
            case .failed: .failed
            case .cancelled: .cancelled
            case .expired: .expired
            default: .failed
            }
          let finalMessage =
            "\(localResult.message)（服务端状态：\(actionClientStateReason(remote.state) ?? remote.state.rawValue)）"
          saveRecord(
            OmniHubAgentPersistedExecutionRecord(
              actionID: actionID,
              phase: reconciledPhase,
              didUnlock: didUnlock,
              statusMessage: finalMessage,
              errorCategory: localResult.errorCategory,
              pendingResult: nil,
              pendingAgentMessage: nil,
              updatedAt: Self.nowUnixSeconds()
            )
          )
          if let onSendHiddenTechnicalResult {
            onSendHiddenTechnicalResult(agentMessage)
          }
          emitFeedback(isError: reconciledPhase != .succeeded, message: finalMessage)
          return
        }
      }
      fallthrough

    default:
      let prefix = localResult.success ? "本地转存已完成" : "本地执行已结束"
      let message =
        "\(prefix)，但同步服务端失败（\(clientError.userVisibleDescription)）；点击重试仅补报结果，不会重复扣分或转存"
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: .pendingResultRetry,
          didUnlock: didUnlock,
          statusMessage: message,
          errorCategory: localResult.errorCategory,
          pendingResult: localResult,
          pendingAgentMessage: agentMessage,
          updatedAt: Self.nowUnixSeconds()
        )
      )
      emitFeedback(isError: true, message: message)
    }
    _ = media
  }

  // MARK: - 错误与辅助处理

  private func loadOrUseCachedDetail(actionID: String) async throws -> OmniHubAgentAction {
    if let cached = inMemoryActions[actionID] {
      return cached
    }
    let fetched = try await actionClient.fetchActionDetail(actionID: actionID)
    inMemoryActions[actionID] = fetched
    return fetched
  }

  private func handlePreClaimDetailError(
    _ error: OmniHubAgentActionClientError,
    actionID: String
  ) {
    switch error {
    case .expired:
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: .expired,
          didUnlock: false,
          statusMessage: error.userVisibleDescription,
          errorCategory: "action_expired",
          pendingResult: nil,
          pendingAgentMessage: nil,
          updatedAt: Self.nowUnixSeconds()
        )
      )
    case .invalidActionID, .notFoundOrForbidden, .conflict, .pluginDisabled:
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: .failed,
          didUnlock: false,
          statusMessage: error.userVisibleDescription,
          errorCategory: "action_unavailable",
          pendingResult: nil,
          pendingAgentMessage: nil,
          updatedAt: Self.nowUnixSeconds()
        )
      )
    default:
      savePhase(
        actionID: actionID,
        phase: .preconditionBlocked,
        didUnlock: false,
        statusMessage: "\(error.userVisibleDescription)（未认领，可点击重试）"
      )
    }
    emitFeedback(isError: true, message: error.userVisibleDescription)
  }

  private func handleClaimError(
    _ error: OmniHubAgentActionClientError,
    actionID: String
  ) async {
    switch error {
    case .expired:
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: .expired,
          didUnlock: false,
          statusMessage: error.userVisibleDescription,
          errorCategory: "action_expired",
          pendingResult: nil,
          pendingAgentMessage: nil,
          updatedAt: Self.nowUnixSeconds()
        )
      )
      emitFeedback(isError: true, message: error.userVisibleDescription)

    case .conflict:
      if let remote = try? await actionClient.fetchActionDetail(actionID: actionID) {
        inMemoryActions[actionID] = remote
        let mappedPhase: OmniHubAgentExecutionPhase =
          switch remote.state {
          case .cancelled: .cancelled
          case .succeeded: .succeeded
          case .failed: .failed
          case .expired: .expired
          default: .ambiguous
          }
        let reason = actionClientStateReason(remote.state) ?? error.userVisibleDescription
        saveRecord(
          OmniHubAgentPersistedExecutionRecord(
            actionID: actionID,
            phase: mappedPhase,
            didUnlock: false,
            statusMessage: reason,
            errorCategory: "claim_conflict",
            pendingResult: nil,
            pendingAgentMessage: nil,
            updatedAt: Self.nowUnixSeconds()
          )
        )
        emitFeedback(isError: mappedPhase != .succeeded, message: reason)
        return
      }
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: .ambiguous,
          didUnlock: false,
          statusMessage: error.userVisibleDescription,
          errorCategory: "claim_conflict",
          pendingResult: nil,
          pendingAgentMessage: nil,
          updatedAt: Self.nowUnixSeconds()
        )
      )
      emitFeedback(isError: true, message: error.userVisibleDescription)

    case .invalidActionID, .notFoundOrForbidden, .pluginDisabled, .invalidPayload:
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: .failed,
          didUnlock: false,
          statusMessage: error.userVisibleDescription,
          errorCategory: "claim_rejected",
          pendingResult: nil,
          pendingAgentMessage: nil,
          updatedAt: Self.nowUnixSeconds()
        )
      )
      emitFeedback(isError: true, message: error.userVisibleDescription)

    case .unauthorized, .forbidden, .invalidResultSubmission:
      savePhase(
        actionID: actionID,
        phase: .preconditionBlocked,
        didUnlock: false,
        statusMessage: "\(error.userVisibleDescription)（尚未完成认领）"
      )
      emitFeedback(isError: true, message: error.userVisibleDescription)

    case .networkError:
      // 认领遇网络超时/中断时先回查一次详情：若服务端仍为 proposed 且未过期才允许安全重试；否则安全锁定。
      if let remote = try? await actionClient.fetchActionDetail(actionID: actionID),
        remote.state == .proposed && !remote.isExpired(nowUnixSeconds: Self.nowUnixSeconds())
      {
        inMemoryActions[actionID] = remote
        let msg = "认领请求超时，服务端尚未消耗该动作，可点击重试"
        savePhase(
          actionID: actionID,
          phase: .preconditionBlocked,
          didUnlock: false,
          statusMessage: msg
        )
        emitFeedback(isError: true, message: msg)
        return
      }
      let msg = "认领结果因网络异常未明；为避免重复消耗积分或转存已安全锁定，请刷新状态核实"
      saveRecord(
        OmniHubAgentPersistedExecutionRecord(
          actionID: actionID,
          phase: .ambiguous,
          didUnlock: false,
          statusMessage: msg,
          errorCategory: "ambiguous_claim_outcome",
          pendingResult: nil,
          pendingAgentMessage: nil,
          updatedAt: Self.nowUnixSeconds()
        )
      )
      emitFeedback(isError: true, message: msg)
    }
  }

  private func presentPan115LoginSheet(for actionID: String) {
    lastPresentedPan115ActionID = actionID
    pendingPan115LoginTarget = OmniHubPendingPan115LoginTarget(actionID: actionID)
  }

  private func presentTurnstileSheet(for claim: OmniHubAgentActionClaim) {
    lastPresentedTurnstileActionID = claim.actionId
    pendingTurnstileTarget = OmniHubPendingTurnstileTarget(
      actionID: claim.actionId,
      tmdbId: Int(claim.media.tmdbId),
      mediaType: claim.media.mediaType.rawValue,
      season: claim.execution.season ?? claim.media.season ?? 0
    )
  }

  private func scheduleTrackedTask(
    for actionID: String,
    operation: @escaping @MainActor (OmniHubAgentActionCoordinator) async -> Void
  ) {
    activeTasks[actionID]?.cancel()
    activeTasks[actionID] = Task { [weak self] in
      guard let self else { return }
      await operation(self)
      self.activeTasks.removeValue(forKey: actionID)
    }
  }

  private func savePhase(
    actionID: String,
    phase: OmniHubAgentExecutionPhase,
    didUnlock: Bool,
    statusMessage: String
  ) {
    let existing = records[actionID]
    saveRecord(
      OmniHubAgentPersistedExecutionRecord(
        actionID: actionID,
        phase: phase,
        didUnlock: didUnlock,
        statusMessage: statusMessage,
        errorCategory: existing?.errorCategory,
        pendingResult: existing?.pendingResult,
        pendingAgentMessage: existing?.pendingAgentMessage,
        updatedAt: Self.nowUnixSeconds()
      )
    )
  }

  private func saveRecord(_ record: OmniHubAgentPersistedExecutionRecord) {
    var next = records
    next[record.actionID] = record
    records = next
    ledger.save(next)
  }

  private func emitFeedback(isError: Bool, message: String) {
    let safe = OmniHubAgentActionRedactor.redact(
      message,
      maxScalars: 240,
      allowNewlines: false
    )
    onFeedback?(isError, safe.isEmpty ? "动作状态已更新" : safe)
  }

  private func collectSensitiveLiterals(
    claim: OmniHubAgentActionClaim,
    unlockResult: Dian115UnlockResult?
  ) -> [String] {
    var literals: [String] = [claim.claimToken]
    if let url = claim.execution.shareUrl, !url.isEmpty { literals.append(url) }
    if let code = claim.execution.receiveCode, !code.isEmpty { literals.append(code) }
    literals.append(contentsOf: claim.execution.offlineUrls)
    if let unlockResult {
      if !unlockResult.shareUrl.isEmpty { literals.append(unlockResult.shareUrl) }
      if !unlockResult.receiveCode.isEmpty { literals.append(unlockResult.receiveCode) }
      if !unlockResult.magnetUrl.isEmpty { literals.append(unlockResult.magnetUrl) }
      literals.append(contentsOf: unlockResult.urls)
    }
    return literals
  }

  private func actionClientStateReason(_ state: OmniHubAgentActionState) -> String? {
    switch state {
    case .proposed: return nil
    case .expired: return "该动作已超过有效期"
    case .cancelled: return "该动作已取消"
    case .claimed, .executing: return "该动作已被认领执行，不可重复确认"
    case .succeeded: return "该动作已完成转存"
    case .failed: return "该动作执行失败"
    }
  }

  private func describeVerificationError(_ error: OmniHubAgentClaimVerificationError) -> String {
    switch error {
    case .actionIDMismatch:
      return "认领返回的动作标识与当前卡片不匹配"
    case .invalidClaimState:
      return "认领返回的动作状态异常，不可执行"
    case .claimExpired:
      return "动作在认领校验时已过期"
    case .unsupportedOperation:
      return "暂不支持该动作操作类型或目标网盘"
    case .directoryKindMismatch:
      return "动作目标目录分类与媒体类型不一致"
    case .detailMismatch(let reason):
      return "认领信息与展示卡片不一致（\(reason)）"
    case .expectedCostMismatch(let expected, let actual):
      return "认领积分消耗校验异常（预期 \(expected)，返回 \(actual)）"
    case .dian115StatusUnavailable(let required):
      return "无法刷新癫影积分状态，暂停消耗 \(required) 积分，请检查网络后重试"
    case .dian115NotAuthenticated(let required):
      return "癫影账号未登录，无法支付 \(required) 积分解锁"
    case .insufficientPoints(let available, let required):
      return "癫影积分不足（当前 \(available) 积分，解锁需 \(required) 积分）"
    case .invalidShareURL:
      return "分享链接协议或格式校验未通过"
    case .missingTransferTarget(let dropped):
      return dropped > 0
        ? "已拦截 \(dropped) 条无效链接，未找到合法的可转存目标"
        : "未获取到可转存的 115 分享或离线链接"
    }
  }

  private func verifyErrorStage(_ error: OmniHubAgentClaimVerificationError) -> String {
    switch error {
    case .dian115StatusUnavailable, .dian115NotAuthenticated, .insufficientPoints,
      .expectedCostMismatch:
      return "points_guard"
    case .invalidShareURL, .missingTransferTarget:
      return "transfer"
    default:
      return "validation"
    }
  }

  private func verifyErrorCategory(_ error: OmniHubAgentClaimVerificationError) -> String {
    switch error {
    case .dian115StatusUnavailable: return "dian115_status_unavailable"
    case .dian115NotAuthenticated: return "dian115_auth_required"
    case .insufficientPoints: return "insufficient_points"
    case .expectedCostMismatch: return "expected_cost_mismatch"
    case .claimExpired: return "action_expired"
    case .invalidShareURL, .missingTransferTarget: return "missing_transfer_target"
    default: return "claim_verification_failed"
    }
  }

  private func categorizeUnlockError(_ error: Error) -> String {
    if let dianError = error as? Dian115Error {
      switch dianError {
      case .turnstileRequired: return "turnstile_required"
      case .authSessionRejected, .emptyCookies: return "dian115_auth_required"
      case .unlockFailed(let code, _):
        return OmniHubAgentActionRedactor.sanitizeToken("unlock_\(code)", fallback: "unlock_failed")
      case .httpError(let code, _): return "dian115_http_\(code)"
      case .networkError: return "dian115_network_error"
      case .invalidJSON: return "dian115_invalid_json"
      case .invalidBaseURL: return "dian115_invalid_url"
      case .signinFailed: return "dian115_signin_failed"
      }
    }
    return "unlock_failed"
  }

  private func categorizeTransferError(_ error: Error, unlockSucceeded: Bool) -> String {
    if let panError = error as? Pan115Error {
      switch panError {
      case .missingCookie, .credentialOffline:
        return unlockSucceeded ? "unlock_succeeded_pan115_offline" : "pan115_credential_offline"
      case .invalidOfflineUrls, .invalidShareURL:
        return unlockSucceeded ? "unlock_succeeded_invalid_target" : "invalid_transfer_target"
      case .httpError(let code, _):
        return unlockSucceeded ? "unlock_succeeded_http_\(code)" : "pan115_http_\(code)"
      case .networkError:
        return unlockSucceeded ? "unlock_succeeded_network_error" : "pan115_network_error"
      case .invalidJSON:
        return unlockSucceeded ? "unlock_succeeded_invalid_json" : "pan115_invalid_json"
      }
    }
    return unlockSucceeded ? "unlock_succeeded_transfer_failed" : "transfer_failed"
  }

  private static func nowUnixSeconds() -> Int64 {
    Int64(Date().timeIntervalSince1970)
  }
}
