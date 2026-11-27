import Foundation
import MoviePilotAPI
import MoviePilotSession
import OmniHubKit

/// OmniHub 智能助手动作客户端错误分类。
enum OmniHubAgentActionClientError: Error, Sendable, Equatable {
  /// `action_id` 不满足 `ohact_[a-z0-9_]{1,58}` 契约格式。
  case invalidActionID
  /// 动作已过期（HTTP 410 或超出 `expires_at`）。
  case expired
  /// 动作不存在、已清理或归属权不匹配（HTTP 404）。
  case notFoundOrForbidden
  /// 动作状态冲突（HTTP 409：已被认领、已完成、已取消或认领令牌不匹配）。
  case conflict
  /// 提交的执行结果报文不满足服务端校验（HTTP 422 或本地契约失败）。
  case invalidResultSubmission
  /// `OmniHubAgentBridge` 插件未启用（HTTP 503）。
  case pluginDisabled
  /// 当前会话登录态无效或已过期（HTTP 401）。
  case unauthorized
  /// 当前账号无权访问（HTTP 403）。
  case forbidden
  /// 返回载荷不符合 `OmniHubAgentAction` v1 契约。
  case invalidPayload
  /// 网络传输、超时或服务暂不可用。
  case networkError(String)

  /// 面向用户与卡片的安全可读错误提示（不含敏感 URL 或凭据）。
  var userVisibleDescription: String {
    switch self {
    case .invalidActionID:
      return "动作标识无效"
    case .expired:
      return "该动作已超出有效期，请重新检索资源后再生成确认动作"
    case .notFoundOrForbidden:
      return "动作不存在、已清理或当前账号无权访问"
    case .conflict:
      return "动作状态已变更（已被认领、取消或完成），不可重复操作"
    case .invalidResultSubmission:
      return "执行结果数据格式校验未通过"
    case .pluginDisabled:
      return "OmniHub 助手桥接插件未启用"
    case .unauthorized:
      return "登录会话已过期，请重新登录"
    case .forbidden:
      return "当前账号无权访问该动作"
    case .invalidPayload:
      return "服务端返回动作数据格式无效"
    case .networkError(let message):
      return message
    }
  }
}

/// 动作详情卡片的界面加载状态枚举。
enum OmniHubAgentActionLoadState: Equatable, Sendable {
  /// 正在通过原生会话拉取动作详情。
  case loading
  /// 动作处于待确认状态且未超过 `expires_at`。
  case ready(OmniHubAgentAction)
  /// 动作已过期（由共享 `expires_at` 或服务端 `expired` 状态/HTTP 410 判定）。
  case expired(OmniHubAgentAction?)
  /// 动作不可用（不存在、无权访问、插件未启用或已被认领/取消/完成）。
  case unavailable(reason: String, action: OmniHubAgentAction?)
  /// 拉取或校验失败，支持用户点击重试。
  case error(message: String)

  /// 根据当前 Unix 秒级时间戳重算过期状态，保证视图展示与共享 `expires_at` 实时一致。
  func resolved(nowUnixSeconds: Int64) -> Self {
    switch self {
    case .ready(let action):
      if action.state == .expired || action.isExpired(nowUnixSeconds: nowUnixSeconds) {
        return .expired(action)
      }
      return self
    case .loading, .expired, .unavailable, .error:
      return self
    }
  }
}

/// 动作详情读取抽象协议，便于注入模拟实现进行视图与状态验证。
@MainActor
protocol OmniHubAgentActionProviding {
  /// 拉取并校验指定 `action_id` 的动作详情，同时返回对应的界面状态。
  func loadState(actionID: String, nowUnixSeconds: Int64) async -> OmniHubAgentActionLoadState
}

/// 上报结果到 `/plugin/OmniHubAgentBridge/actions/{id}/result` 的请求载荷（支持附带可选 `claim_token`）。
private struct OmniHubAgentActionResultSubmissionBody: Encodable, Sendable {
  let schemaVersion: Int
  let actionId: String
  let state: OmniHubAgentActionState
  let stage: String
  let success: Bool
  let errorCategory: String?
  let message: String
  let addedCount: Int
  let alreadyExistsCount: Int
  let transferredDirectory: String?
  let claimToken: String?

  init(result: OmniHubAgentActionResult, claimToken: String?) {
    schemaVersion = result.schemaVersion
    actionId = result.actionId
    state = result.state
    stage = result.stage
    success = result.success
    errorCategory = result.errorCategory
    message = result.message
    addedCount = result.addedCount
    alreadyExistsCount = result.alreadyExistsCount
    transferredDirectory = result.transferredDirectory
    let trimmedToken = claimToken?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.claimToken = (trimmedToken?.isEmpty == false) ? trimmedToken : nil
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
    case claimToken = "claim_token"
  }
}

/// 基于宿主 `NativeSession` 的 OmniHub 动作详情、认领与结果回传客户端（严禁绕过会话传输或使用全局 Cookie）。
@MainActor
struct OmniHubAgentActionClient: OmniHubAgentActionProviding {
  /// 后端插件注册 ID。
  static let pluginID = "OmniHubAgentBridge"

  private let session: NativeSession

  /// 使用当前活跃的原生认证会话初始化客户端。
  init(session: NativeSession) {
    self.session = session
  }

  /// 通过原生 `NativeSession` 请求 `/api/v1/plugin/OmniHubAgentBridge/actions/{action_id}` 并校验响应契约。
  func fetchActionDetail(actionID: String) async throws -> OmniHubAgentAction {
    try validateActionID(actionID)
    return try await performValidatedRequest(
      path: ["plugin", Self.pluginID, "actions", actionID],
      method: .get,
      fallbackErrorMessage: "获取动作详情失败，请稍后重试"
    ) { data in
      try OmniHubAgentAction.decodeAndValidate(from: data)
    }
  }

  /// 通过原生 `NativeSession` 请求 `POST /api/v1/plugin/OmniHubAgentBridge/actions/{action_id}/claim` 一次性认领动作。
  func claimAction(actionID: String) async throws -> OmniHubAgentActionClaim {
    try validateActionID(actionID)
    return try await performValidatedRequest(
      path: ["plugin", Self.pluginID, "actions", actionID, "claim"],
      method: .post,
      fallbackErrorMessage: "认领动作失败，请稍后重试"
    ) { data in
      try OmniHubAgentActionClaim.decodeAndValidate(from: data)
    }
  }

  /// 通过原生 `NativeSession` 请求 `POST /api/v1/plugin/OmniHubAgentBridge/actions/{action_id}/result` 幂等提交终态结果。
  func submitResult(
    actionID: String,
    result: OmniHubAgentActionResult,
    claimToken: String? = nil
  ) async throws -> OmniHubAgentActionResult {
    try validateActionID(actionID)
    guard result.actionId == actionID else {
      throw OmniHubAgentActionClientError.invalidResultSubmission
    }
    do {
      try result.validate()
    } catch {
      throw OmniHubAgentActionClientError.invalidResultSubmission
    }
    let bodyData: Data
    do {
      bodyData = try JSONEncoder().encode(
        OmniHubAgentActionResultSubmissionBody(result: result, claimToken: claimToken)
      )
    } catch {
      throw OmniHubAgentActionClientError.invalidResultSubmission
    }
    return try await performValidatedRequest(
      path: ["plugin", Self.pluginID, "actions", actionID, "result"],
      method: .post,
      body: bodyData,
      fallbackErrorMessage: "上报执行结果失败，请稍后重试"
    ) { data in
      try OmniHubAgentActionResult.decodeAndValidate(from: data)
    }
  }

  /// 拉取动作详情并依据共享 `expires_at` 与动作状态机映射为界面展示状态。
  func loadState(
    actionID: String,
    nowUnixSeconds: Int64 = Int64(Date().timeIntervalSince1970)
  ) async -> OmniHubAgentActionLoadState {
    do {
      let action = try await fetchActionDetail(actionID: actionID)
      return Self.mapAction(action, nowUnixSeconds: nowUnixSeconds)
    } catch is CancellationError {
      return .loading
    } catch let clientError as OmniHubAgentActionClientError {
      return Self.mapClientError(clientError)
    } catch {
      return .error(message: "获取动作详情失败，请稍后重试")
    }
  }

  /// 将已校验的 `OmniHubAgentAction` 模型映射为界面状态。
  static func mapAction(
    _ action: OmniHubAgentAction,
    nowUnixSeconds: Int64 = Int64(Date().timeIntervalSince1970)
  ) -> OmniHubAgentActionLoadState {
    if action.state == .expired || action.isExpired(nowUnixSeconds: nowUnixSeconds) {
      return .expired(action)
    }
    switch action.state {
    case .proposed:
      return .ready(action)
    case .expired:
      return .expired(action)
    case .cancelled:
      return .unavailable(reason: "该动作已取消", action: action)
    case .claimed, .executing:
      return .unavailable(reason: "该动作已被认领执行，不可重复确认", action: action)
    case .succeeded:
      return .unavailable(reason: "该动作已完成转存", action: action)
    case .failed:
      return .unavailable(reason: "该动作执行失败，请重新发起检索", action: action)
    }
  }

  // MARK: - 私有请求与错误映射

  private func validateActionID(_ actionID: String) throws {
    do {
      try OmniHubAgentActionMarker.validateActionID(actionID)
    } catch {
      throw OmniHubAgentActionClientError.invalidActionID
    }
  }

  private func performValidatedRequest<Value>(
    path: [String],
    method: APIMethod,
    body: Data? = nil,
    fallbackErrorMessage: String,
    decode: (Data) throws -> Value
  ) async throws -> Value {
    do {
      try session.checkActive()
      let endpoint = try APIEndpoint(
        path: path,
        method: method,
        body: body,
        responseContract: .payload,
        timeout: 20
      )
      let response = try await session.requestPayload(endpoint)
      return try decode(response.value)
    } catch let error as OmniHubAgentActionClientError {
      throw error
    } catch is CancellationError {
      throw CancellationError()
    } catch let failure as NativeSessionFailure {
      switch failure {
      case .notAuthenticated, .invalidated, .identityMismatch, .superseded, .authentication:
        throw OmniHubAgentActionClientError.unauthorized
      case .permissionDenied:
        throw OmniHubAgentActionClientError.forbidden
      case .storageUnavailable:
        throw OmniHubAgentActionClientError.networkError("本地会话存储不可用，请稍后重试")
      case .api(let apiError):
        throw Self.mapAPIError(apiError)
      }
    } catch let apiError as APIError {
      throw Self.mapAPIError(apiError)
    } catch is DecodingError, is OmniHubAgentActionValidationError {
      throw OmniHubAgentActionClientError.invalidPayload
    } catch {
      throw OmniHubAgentActionClientError.networkError(fallbackErrorMessage)
    }
  }

  /// 将底层 `APIError` 映射为稳定的客户端错误分类。
  private static func mapAPIError(_ error: APIError) -> OmniHubAgentActionClientError {
    switch error {
    case .invalidEndpoint:
      return .invalidActionID
    case .invalidCredential, .unauthorized:
      return .unauthorized
    case .forbidden:
      return .forbidden
    case .notFound:
      return .notFoundOrForbidden
    case .httpStatus(409):
      return .conflict
    case .httpStatus(410):
      return .expired
    case .httpStatus(422):
      return .invalidResultSubmission
    case .httpStatus(503):
      return .pluginDisabled
    case .httpStatus(let code):
      return .networkError("服务返回状态码 \(code)，请稍后重试")
    case .timedOut:
      return .networkError("请求动作服务超时，请稍后重试")
    case .rateLimited:
      return .networkError("请求过于频繁，请稍后再试")
    case .cloudflareAccessRequired:
      return .networkError("需要完成 Cloudflare Access 访问验证")
    case .invalidResponse, .responseTooLarge:
      return .invalidPayload
    case .unavailable, .redirectRefused, .businessFailure:
      return .networkError("暂时无法连接 OmniHub 助手桥接服务")
    }
  }

  /// 将客户端错误分类映射为用户可读的卡片状态。
  private static func mapClientError(
    _ error: OmniHubAgentActionClientError
  ) -> OmniHubAgentActionLoadState {
    switch error {
    case .invalidActionID:
      return .unavailable(reason: error.userVisibleDescription, action: nil)
    case .expired:
      return .expired(nil)
    case .notFoundOrForbidden, .conflict, .pluginDisabled:
      return .unavailable(reason: error.userVisibleDescription, action: nil)
    case .invalidResultSubmission, .unauthorized, .forbidden, .invalidPayload, .networkError:
      return .error(message: error.userVisibleDescription)
    }
  }
}
