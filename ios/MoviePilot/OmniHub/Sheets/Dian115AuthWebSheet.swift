import OmniHubKit
import SwiftUI
import WebKit

/// 癫影 115 授权续期弹窗：使用独立 `WKWebsiteDataStore.nonPersistent()` 与 `DianLoginBridge`，
/// 在用户真实完成登录后采集包含 `HttpOnly` 在内的完整 Cookie 回传 `/api/auth/session`。
@MainActor
struct Dian115AuthWebSheet: View {
  @ObservedObject var store: OmniHubStore
  let onSuccess: @MainActor () -> Void

  @Environment(\.dismiss) private var dismiss

  @State private var dataStore: WKWebsiteDataStore = Dian115WebKitSupport.makeIsolatedDataStore()
  @State private var isPrepared = false
  @State private var isSubmitting = false
  @State private var statusText = "正在准备独立隔离授权环境…"
  @State private var errorMessage: String?

  init(
    store: OmniHubStore = .shared,
    onSuccess: @escaping @MainActor () -> Void = {}
  ) {
    self.store = store
    self.onSuccess = onSuccess
  }

  var body: some View {
    NavigationStack {
      ZStack {
        OmniHubBackground()
        VStack(spacing: 10) {
          statusBar

          if let errorMessage {
            OmniHubFeedbackBanner(tone: .error, message: errorMessage) {
              self.errorMessage = nil
            }
            .padding(.horizontal, 14)
          }

          if isPrepared {
            Dian115AuthWebView(
              dataStore: dataStore,
              onStatusChanged: { text in
                statusText = text
              },
              onLoginCompleted: { userData in
                Task { await collectCookiesAndSubmit(userData: userData) }
              },
              onWebError: { err in
                errorMessage = err
              }
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
          } else {
            Spacer()
            ProgressView("正在预取授权 Cookie…")
            Spacer()
          }
        }
      }
      .navigationTitle("癫影授权续期")
      .navigationBarTitleDisplayMode(.inline)
      .omniTopNavigationBar()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("取消") {
            dismiss()
          }
        }
      }
    }
    .task {
      guard !isPrepared else { return }
      await Dian115WebKitSupport.prefetchAndInjectCookies(
        into: dataStore, client: store.dian115Client)
      statusText = "请完成癫影页面登录（客户端不会代填任何账号密码）"
      isPrepared = true
    }
  }

  private var statusBar: some View {
    OmniHubPanel(padding: 10, showsShadow: false) {
      HStack(spacing: 8) {
        if isSubmitting {
          ProgressView().controlSize(.small)
        } else {
          Image(systemName: "lock.shield.fill")
            .foregroundStyle(OmniHubTheme.info)
        }
        Text(statusText)
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(2)
        Spacer(minLength: 4)
        OmniHubBadge("独立容器", tint: OmniHubTheme.cyan)
      }
    }
    .padding(.horizontal, 12)
    .padding(.top, 8)
  }

  private func collectCookiesAndSubmit(userData: [String: OmniJSONValue]?) async {
    guard !isSubmitting else { return }
    isSubmitting = true
    errorMessage = nil
    statusText = "检测到登录成功，正在采集完整 HttpOnly Cookie 并回传网关…"
    defer { isSubmitting = false }

    let authKeywords = ["portal", "session", "browser", "token", "auth"]
    var collectedItems: [Dian115AuthCookieItem] = []

    // 多次重试读取 `WKHTTPCookieStore`，确保异步落盘的 HttpOnly Cookie 完整就绪。
    for attempt in 0..<5 {
      let allCookies = await dataStore.httpCookieStore.allCookies()
      let dianCookies = allCookies.filter { cookie in
        let domain = cookie.domain.lowercased()
        return domain == "m.dian115.com"
          || domain == ".dian115.com"
          || domain.hasSuffix(".dian115.com")
      }
      let hasKeyToken = dianCookies.contains { cookie in
        let lower = cookie.name.lowercased()
        return authKeywords.contains { lower.contains($0) }
      }
      if !dianCookies.isEmpty && (hasKeyToken || attempt == 4) {
        collectedItems = dianCookies.map { cookie in
          Dian115AuthCookieItem(
            name: cookie.name,
            value: cookie.value,
            domain: cookie.domain,
            path: cookie.path
          )
        }
        break
      }
      try? await Task.sleep(for: .milliseconds(450))
    }

    guard !collectedItems.isEmpty else {
      errorMessage = "未检测到有效的 m.dian115.com 登录 Cookie，请确认已在页面中完成登录"
      statusText = "等待重新登录…"
      return
    }

    let cookieString = collectedItems.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")

    do {
      _ = try await store.dian115Client.submitAuthSession(
        cookies: collectedItems,
        userData: userData,
        cookieString: cookieString
      )
      await store.refreshDian115Status()
      statusText = "授权续期成功"
      onSuccess()
      dismiss()
    } catch {
      errorMessage = store.humanReadableError(error)
      statusText = "回传网关失败，请重试"
    }
  }
}

@MainActor
private struct Dian115AuthWebView: UIViewRepresentable {
  let dataStore: WKWebsiteDataStore
  let onStatusChanged: @MainActor (String) -> Void
  let onLoginCompleted: @MainActor ([String: OmniJSONValue]?) -> Void
  let onWebError: @MainActor (String) -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator(
      onStatusChanged: onStatusChanged,
      onLoginCompleted: onLoginCompleted,
      onWebError: onWebError
    )
  }

  func makeUIView(context: Context) -> WKWebView {
    let userController = WKUserContentController()
    userController.add(
      OmniHubWeakScriptMessageHandler(context.coordinator), name: "DianLoginBridge")

    let config = WKWebViewConfiguration()
    config.websiteDataStore = dataStore
    config.userContentController = userController
    config.defaultWebpagePreferences.allowsContentJavaScript = true

    let webView = WKWebView(frame: .zero, configuration: config)
    webView.customUserAgent = Dian115WebKitSupport.mobileSafariUserAgent
    webView.navigationDelegate = context.coordinator
    context.coordinator.webView = webView

    if let loginURL = URL(string: "https://m.dian115.com/login") {
      webView.load(URLRequest(url: loginURL))
    }
    return webView
  }

  func updateUIView(_ uiView: WKWebView, context: Context) {}

  static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
    uiView.configuration.userContentController.removeScriptMessageHandler(
      forName: "DianLoginBridge")
    uiView.navigationDelegate = nil
  }

  @MainActor
  final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    weak var webView: WKWebView?
    let onStatusChanged: @MainActor (String) -> Void
    let onLoginCompleted: @MainActor ([String: OmniJSONValue]?) -> Void
    let onWebError: @MainActor (String) -> Void
    private var didCompleteLogin = false

    init(
      onStatusChanged: @escaping @MainActor (String) -> Void,
      onLoginCompleted: @escaping @MainActor ([String: OmniJSONValue]?) -> Void,
      onWebError: @escaping @MainActor (String) -> Void
    ) {
      self.onStatusChanged = onStatusChanged
      self.onLoginCompleted = onLoginCompleted
      self.onWebError = onWebError
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      guard let url = webView.url else { return }
      let path = url.path.lowercased()

      if url.host?.lowercased().contains("dian115.com") == true, !path.contains("/login"),
        path != "/"
      {
        triggerLoginSuccess(userData: nil)
        return
      }

      if path.contains("/login") {
        let script = """
          (function() {
            if (window.__omniDianLoginInjected) return;
            window.__omniDianLoginInjected = true;
            try {
              localStorage.removeItem('portal_user');
              sessionStorage.removeItem('portal_user');
            } catch (e) {}

            function parseUserData(raw) {
              try {
                if (!raw) return null;
                var parsed = JSON.parse(raw);
                return (parsed && typeof parsed === 'object') ? parsed : null;
              } catch (e) { return null; }
            }

            function reportSuccess(raw) {
              if (window.__omniLoginReported) return;
              window.__omniLoginReported = true;
              if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.DianLoginBridge) {
                window.webkit.messageHandlers.DianLoginBridge.postMessage({
                  event: 'login_success',
                  user_data: parseUserData(raw)
                });
              }
            }

            window.addEventListener('storage', function(ev) {
              if (ev.key === 'portal_user' && ev.newValue) {
                reportSuccess(ev.newValue);
              }
            });

            var autoClicked = false;
            setInterval(function() {
              try {
                var userVal = localStorage.getItem('portal_user') || sessionStorage.getItem('portal_user');
                if (userVal && userVal.length > 2) {
                  reportSuccess(userVal);
                  return;
                }
                if (!autoClicked) {
                  var turnstileInput = document.querySelector('[name="cf-turnstile-response"]');
                  if (turnstileInput && turnstileInput.value && turnstileInput.value.length > 20) {
                    var submitBtn = document.querySelector('button[type="submit"], .login-btn, button');
                    if (submitBtn) {
                      autoClicked = true;
                      submitBtn.scrollIntoView({ behavior: 'smooth', block: 'center' });
                      submitBtn.click();
                    }
                  }
                }
              } catch (e) {}
            }, 1000);
          })();
          """
        webView.evaluateJavaScript(script, completionHandler: nil)
      }
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      onWebError("页面加载失败：\(error.localizedDescription)")
    }

    func webView(
      _ webView: WKWebView,
      didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: Error
    ) {
      onWebError("连接癫影授权页失败：\(error.localizedDescription)")
    }

    func userContentController(
      _ userContentController: WKUserContentController,
      didReceive message: WKScriptMessage
    ) {
      guard message.name == "DianLoginBridge",
        let dict = message.body as? [String: Any],
        let event = dict["event"] as? String,
        event == "login_success"
      else { return }

      var mappedUserData: [String: OmniJSONValue]?
      if let rawUserDict = dict["user_data"] as? [String: Any] {
        mappedUserData = Self.convertToJSONDictionary(rawUserDict)
      }
      triggerLoginSuccess(userData: mappedUserData)
    }

    private func triggerLoginSuccess(userData: [String: OmniJSONValue]?) {
      guard !didCompleteLogin else { return }
      didCompleteLogin = true
      onStatusChanged("已捕捉到登录事件，正在读取 Cookie…")
      onLoginCompleted(userData)
    }

    private static func convertToJSONDictionary(_ dict: [String: Any]) -> [String: OmniJSONValue] {
      var result: [String: OmniJSONValue] = [:]
      for (key, value) in dict {
        result[key] = convertToJSONValue(value)
      }
      return result
    }

    private static func convertToJSONValue(_ value: Any) -> OmniJSONValue {
      if let boolVal = value as? Bool { return .bool(boolVal) }
      if let intVal = value as? Int64 { return .int(intVal) }
      if let intVal = value as? Int { return .int(Int64(intVal)) }
      if let doubleVal = value as? Double { return .double(doubleVal) }
      if let strVal = value as? String { return .string(strVal) }
      if let dictVal = value as? [String: Any] { return .object(convertToJSONDictionary(dictVal)) }
      if let arrayVal = value as? [Any] { return .array(arrayVal.map(convertToJSONValue)) }
      return .null
    }
  }
}
