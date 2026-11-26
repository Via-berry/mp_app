import OmniHubKit
import SwiftUI
import WebKit

/// 癫影 Cloudflare Turnstile 人机验证弹窗：使用独立 `WKWebsiteDataStore.nonPersistent()` 与 `DianUnlockBridge`，
/// 加载 `Dian115ResourceKey.verifyPageURL(...)` 并注入显式 Turnstile widget 获取 Token。
@MainActor
struct Dian115TurnstileVerifySheet: View {
  @ObservedObject var store: OmniHubStore
  let tmdbId: Int?
  let mediaType: String
  let season: Int
  let onTokenReceived: @MainActor (String) -> Void
  let onFallbackUnlockSucceeded: @MainActor () -> Void

  @Environment(\.dismiss) private var dismiss

  @State private var dataStore: WKWebsiteDataStore = Dian115WebKitSupport.makeIsolatedDataStore()
  @State private var isPrepared = false
  @State private var statusText = "正在加载 Turnstile 验证环境…"
  @State private var errorMessage: String?

  private var targetURL: URL {
    Dian115ResourceKey.verifyPageURL(mediaType: mediaType, tmdbId: tmdbId, season: season)
  }

  var body: some View {
    NavigationStack {
      ZStack {
        OmniHubBackground()
        VStack(spacing: 10) {
          OmniHubPanel(padding: 10, showsShadow: false) {
            HStack(spacing: 8) {
              Image(systemName: "checkmark.shield.fill")
                .foregroundStyle(OmniHubTheme.warning)
              Text(statusText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(2)
              Spacer()
              OmniHubBadge("独立容器", tint: OmniHubTheme.cyan)
            }
          }
          .padding(.horizontal, 12)
          .padding(.top, 8)

          if let errorMessage {
            OmniHubFeedbackBanner(tone: .error, message: errorMessage) {
              self.errorMessage = nil
            }
            .padding(.horizontal, 12)
          }

          if isPrepared {
            Dian115TurnstileWebView(
              targetURL: targetURL,
              dataStore: dataStore,
              onToken: { token in
                statusText = "验证通过，正在提交解锁…"
                dismiss()
                onTokenReceived(token)
              },
              onFallbackUnlockOk: {
                statusText = "页面解锁成功"
                dismiss()
                onFallbackUnlockSucceeded()
              },
              onError: { err in
                errorMessage = err
              }
            )
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
          } else {
            Spacer()
            ProgressView("正在预注入授权 Cookie…")
            Spacer()
          }
        }
      }
      .navigationTitle("Turnstile 人机验证")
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
      statusText = "请在下方完成 Cloudflare Turnstile 验证"
      isPrepared = true
    }
  }
}

@MainActor
private struct Dian115TurnstileWebView: UIViewRepresentable {
  static let siteKey = "0x4AAAAAADi7p3XK5mZ5PKSv"

  let targetURL: URL
  let dataStore: WKWebsiteDataStore
  let onToken: @MainActor (String) -> Void
  let onFallbackUnlockOk: @MainActor () -> Void
  let onError: @MainActor (String) -> Void

  func makeCoordinator() -> Coordinator {
    Coordinator(
      onToken: onToken,
      onFallbackUnlockOk: onFallbackUnlockOk,
      onError: onError
    )
  }

  func makeUIView(context: Context) -> WKWebView {
    let userController = WKUserContentController()
    userController.add(
      OmniHubWeakScriptMessageHandler(context.coordinator), name: "DianUnlockBridge")

    let config = WKWebViewConfiguration()
    config.websiteDataStore = dataStore
    config.userContentController = userController
    config.defaultWebpagePreferences.allowsContentJavaScript = true

    let webView = WKWebView(frame: .zero, configuration: config)
    webView.customUserAgent = Dian115WebKitSupport.mobileSafariUserAgent
    webView.navigationDelegate = context.coordinator
    webView.load(URLRequest(url: targetURL))
    return webView
  }

  func updateUIView(_ uiView: WKWebView, context: Context) {}

  static func dismantleUIView(_ uiView: WKWebView, coordinator: Coordinator) {
    uiView.configuration.userContentController.removeScriptMessageHandler(
      forName: "DianUnlockBridge")
    uiView.navigationDelegate = nil
  }

  @MainActor
  final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let onToken: @MainActor (String) -> Void
    let onFallbackUnlockOk: @MainActor () -> Void
    let onError: @MainActor (String) -> Void
    private var didDeliverResult = false

    init(
      onToken: @escaping @MainActor (String) -> Void,
      onFallbackUnlockOk: @escaping @MainActor () -> Void,
      onError: @escaping @MainActor (String) -> Void
    ) {
      self.onToken = onToken
      self.onFallbackUnlockOk = onFallbackUnlockOk
      self.onError = onError
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
      let injectionScript = """
        (function() {
          if (window.__omniTurnstileInjected) return;
          window.__omniTurnstileInjected = true;

          // 兜底拦截 /unlock 与 /portal fetch 响应
          if (window.fetch) {
            var origFetch = window.fetch;
            window.fetch = function() {
              var args = arguments;
              var urlStr = (typeof args[0] === 'string') ? args[0] : (args[0] && args[0].url ? args[0].url : '');
              return origFetch.apply(this, args).then(function(response) {
                try {
                  if (urlStr.indexOf('/unlock') !== -1 || urlStr.indexOf('/portal') !== -1) {
                    response.clone().json().then(function(json) {
                      if (json && json.code === 'ok' && window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.DianUnlockBridge) {
                        window.webkit.messageHandlers.DianUnlockBridge.postMessage({ type: 'fallback_ok' });
                      }
                    }).catch(function() {});
                  }
                } catch (e) {}
                return response;
              });
            };
          }

          var containerId = 'omni-turnstile-box';
          var existing = document.getElementById(containerId);
          if (!existing) {
            var wrapper = document.createElement('div');
            wrapper.id = containerId;
            wrapper.style.position = 'fixed';
            wrapper.style.left = '0';
            wrapper.style.right = '0';
            wrapper.style.bottom = '16px';
            wrapper.style.zIndex = '999999';
            wrapper.style.display = 'flex';
            wrapper.style.justifyContent = 'center';
            wrapper.style.padding = '12px';
            document.body.appendChild(wrapper);
          }

          function renderWidget() {
            if (!window.turnstile) return false;
            try {
              window.turnstile.render('#' + containerId, {
                sitekey: '\(Dian115TurnstileWebView.siteKey)',
                action: 'portal_unlock',
                theme: 'dark',
                language: 'zh-CN',
                callback: function(token) {
                  if (window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.DianUnlockBridge) {
                    window.webkit.messageHandlers.DianUnlockBridge.postMessage({
                      type: 'token',
                      token: token
                    });
                  }
                }
              });
              return true;
            } catch (e) {
              return false;
            }
          }

          if (!renderWidget()) {
            var script = document.createElement('script');
            script.src = 'https://challenges.cloudflare.com/turnstile/v0/api.js?render=explicit';
            script.async = true;
            script.defer = true;
            script.onload = function() {
              renderWidget();
            };
            document.head.appendChild(script);
          }
        })();
        """
      webView.evaluateJavaScript(injectionScript, completionHandler: nil)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
      onError("验证页加载失败：\(error.localizedDescription)")
    }

    func webView(
      _ webView: WKWebView,
      didFailProvisionalNavigation navigation: WKNavigation!,
      withError error: Error
    ) {
      onError("连接验证页失败：\(error.localizedDescription)")
    }

    func userContentController(
      _ userContentController: WKUserContentController,
      didReceive message: WKScriptMessage
    ) {
      guard message.name == "DianUnlockBridge",
        let body = message.body as? [String: Any],
        let type = body["type"] as? String,
        !didDeliverResult
      else { return }

      if type == "token", let token = body["token"] as? String, !token.isEmpty {
        didDeliverResult = true
        onToken(token)
      } else if type == "fallback_ok" {
        didDeliverResult = true
        onFallbackUnlockOk()
      }
    }
  }
}
