import Foundation
import MoviePilotAPI
import MoviePilotSession
import OmniHubKit

/// OmniHub 智能助手动作详情客户端错误分类。
enum OmniHubAgentActionClientError: Error, Sendable, Equatable {
  /// `action_id` 不满足 `ohact_[a-z0-9_]{1,58}` 契约格式。
  case invalidActionID
  /// 动作已过期（HTTP 410 或超出 `expires_at`）。
  case expired
  /// 动作不存在、已清理或归属权不匹配（HTTP 404）。
  case notFoundOrForbidden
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

/// 基于宿主 `NativeSession` 的 OmniHub 动作详情只读客户端（严禁绕过会话传输或使用全局 Cookie）。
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
    do {
      try OmniHubAgentActionMarker.validateActionID(actionID)
    } catch {
      throw OmniHubAgentActionClientError.invalidActionID
    }

    do {
      try session.checkActive()
      let endpoint = try APIEndpoint(
        path: ["plugin", Self.pluginID, "actions", actionID],
        method: .get,
        responseContract: .payload,
        timeout: 20
      )
      let response = try await session.requestPayload(endpoint)
      return try OmniHubAgentAction.decodeAndValidate(from: response.value)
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
      throw OmniHubAgentActionClientError.networkError("获取动作详情失败，请稍后重试")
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
    case .httpStatus(410):
      return .expired
    case .httpStatus(503):
      return .pluginDisabled
    case .httpStatus(let code):
      return .networkError("服务返回状态码 \(code)，请稍后重试")
    case .timedOut:
      return .networkError("请求动作详情超时，请稍后重试")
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
      return .unavailable(reason: "动作标识无效", action: nil)
    case .expired:
      return .expired(nil)
    case .notFoundOrForbidden:
      return .unavailable(reason: "动作不存在、已清理或当前账号无权访问", action: nil)
    case .pluginDisabled:
      return .unavailable(reason: "OmniHub 助手桥接插件未启用", action: nil)
    case .unauthorized:
      return .error(message: "登录会话已过期，请重新登录")
    case .forbidden:
      return .error(message: "当前账号无权访问该动作")
    case .invalidPayload:
      return .error(message: "动作详情数据格式无效")
    case .networkError(let message):
      return .error(message: message)
    }
  }
}
