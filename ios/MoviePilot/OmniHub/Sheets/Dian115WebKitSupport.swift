import Foundation
import OmniHubKit
import WebKit

/// 癫影独立隔离 WebView 公共支撑：提供独立非持久化 `WKWebsiteDataStore`、弱引用消息桥接与网关 Cookie 预注入。
@MainActor
enum Dian115WebKitSupport {
  static let mobileSafariUserAgent =
    "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"

  /// 创建严格隔离的独立非持久化 `WKWebsiteDataStore`，严禁与主会话或系统默认容器共享 Cookie。
  static func makeIsolatedDataStore() -> WKWebsiteDataStore {
    WKWebsiteDataStore.nonPersistent()
  }

  /// 通过 `GET /api/auth/cookies` 预取网关授权 Cookie 并写入独立 `WKHTTPCookieStore`。
  static func prefetchAndInjectCookies(
    into dataStore: WKWebsiteDataStore,
    client: Dian115Client
  ) async {
    guard let resp = try? await client.fetchAuthCookies() else { return }
    let parsed = resp.parsedCookies(domains: ["m.dian115.com", ".dian115.com"], path: "/")
    let cookieStore = dataStore.httpCookieStore
    for item in parsed {
      let properties: [HTTPCookiePropertyKey: Any] = [
        .name: item.name,
        .value: item.value,
        .domain: item.domain,
        .path: item.path,
        .secure: "TRUE",
      ]
      if let cookie = HTTPCookie(properties: properties) {
        await cookieStore.setCookie(cookie)
      }
    }
  }
}

/// 防止 `WKUserContentController` 强引用 Coordinator 造成内存泄漏的弱引用桥接。
final class OmniHubWeakScriptMessageHandler: NSObject, WKScriptMessageHandler {
  weak var target: (any WKScriptMessageHandler)?

  init(_ target: any WKScriptMessageHandler) {
    self.target = target
  }

  func userContentController(
    _ userContentController: WKUserContentController,
    didReceive message: WKScriptMessage
  ) {
    target?.userContentController(userContentController, didReceive: message)
  }
}
