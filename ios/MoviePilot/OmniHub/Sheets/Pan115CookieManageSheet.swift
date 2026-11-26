import OmniHubKit
import SwiftUI

/// 115 Cookie 独立管理弹层：基于独立 Keychain 持久化、展示脱敏摘要、探针检测、扫码登录入口与防误覆盖保存。
@MainActor
struct Pan115CookieManageSheet: View {
  @ObservedObject var store: OmniHubStore
  @Environment(\.dismiss) private var dismiss

  @State private var cookieInput: String
  @State private var feedback: (tone: OmniHubFeedbackBanner.Tone, message: String)?
  @State private var showsQrLoginSheet = false
  @State private var showsClearConfirm = false

  init(store: OmniHubStore = .shared) {
    self.store = store
    _cookieInput = State(initialValue: store.pan115MaskedCookie)
  }

  private var statusDisplay: (text: String, tint: Color) {
    switch store.pan115Status {
    case .online: return ("在线可用", OmniHubTheme.success)
    case .offline: return ("离线或未配置", OmniHubTheme.danger)
    case .unknown: return ("待检测", OmniHubTheme.warning)
    }
  }

  var body: some View {
    NavigationStack {
      ZStack {
        OmniHubBackground()
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            statusCard

            if let feedback {
              OmniHubFeedbackBanner(tone: feedback.tone, message: feedback.message) {
                self.feedback = nil
              }
            }

            cookieEditorCard
          }
          .padding(OmniHubTheme.defaultMargin)
        }
        .scrollIndicators(.hidden)
      }
      .navigationTitle("115 凭证与 Cookie")
      .navigationBarTitleDisplayMode(.inline)
      .omniTopNavigationBar()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("关闭") {
            dismiss()
          }
        }
      }
    }
    .sheet(isPresented: $showsQrLoginSheet) {
      One115QrLoginSheet(store: store) {
        cookieInput = store.pan115MaskedCookie
        feedback = (.success, "115 扫码登录成功，已更新独立 Keychain 凭证")
      }
      .omniGlassSheet()
      .omniAdaptiveSheetSizing()
    }
    .alert("清除 115 Cookie", isPresented: $showsClearConfirm) {
      Button("确认清除", role: .destructive) {
        _ = store.clearPan115Cookie()
        cookieInput = ""
        feedback = (.info, "已清除独立 Keychain 中的 115 Cookie")
      }
      Button("取消", role: .cancel) {}
    } message: {
      Text("清除后将无法执行 115 分享与离线转存，不影响 MoviePilot 主服务登录状态。")
    }
  }

  private var statusCard: some View {
    OmniHubPanel(padding: 14) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 8) {
          Circle()
            .fill(statusDisplay.tint)
            .frame(width: 8, height: 8)
          Text(store.pan115UidSummary)
            .font(.subheadline.weight(.semibold))
          Spacer()
          OmniHubBadge(statusDisplay.text, tint: statusDisplay.tint)
        }

        if let statusErr = store.pan115StatusError {
          Text(statusErr)
            .font(.caption)
            .foregroundStyle(OmniHubTheme.warning)
        }

        HStack(spacing: 10) {
          Button {
            Task {
              let result = await store.checkPan115CredentialStatus()
              if result == .online {
                feedback = (.success, "115 凭证探针检测通过（在线）")
              } else {
                feedback = (.warning, "115 凭证无效或已过期，请扫码或重新粘贴完整 Cookie")
              }
            }
          } label: {
            HStack(spacing: 6) {
              if store.isCheckingPan115Status {
                ProgressView().controlSize(.small)
              } else {
                Image(systemName: "waveform.path.ecg")
              }
              Text("检测状态")
            }
            .font(.caption.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
          }
          .buttonStyle(.bordered)
          .disabled(store.isCheckingPan115Status)

          Button {
            showsQrLoginSheet = true
          } label: {
            Label("扫码登录", systemImage: "qrcode.viewfinder")
              .font(.caption.weight(.semibold))
              .frame(maxWidth: .infinity)
              .padding(.vertical, 6)
          }
          .buttonStyle(.borderedProminent)
          .tint(OmniHubTheme.accentColor)
        }
      }
    }
  }

  private var cookieEditorCard: some View {
    OmniHubPanel(padding: 14) {
      VStack(alignment: .leading, spacing: 10) {
        Text("手动编辑 115 Cookie")
          .font(.subheadline.weight(.semibold))

        TextEditor(text: $cookieInput)
          .font(.caption.monospaced())
          .frame(minHeight: 110)
          .scrollContentBackground(.hidden)
          .omniInputFieldStyle()
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()

        Text(
          "安全说明：回显使用脱敏格式（含 ***），若未替换为完整 Cookie 直接保存，系统会跳过写入以防止覆盖真实凭证；留空保存或点击清除可移除凭证。"
        )
        .font(.caption2)
        .foregroundStyle(.secondary)

        HStack(spacing: 10) {
          Button(role: .destructive) {
            showsClearConfirm = true
          } label: {
            Text("清除凭证")
              .font(.caption.weight(.semibold))
              .padding(.vertical, 6)
          }
          .buttonStyle(.bordered)
          .disabled(!store.pan115HasCookie)

          OmniHubPrimaryButton("保存 Cookie", symbol: "checkmark.circle.fill") {
            saveCookieInput()
          }
        }
      }
    }
  }

  private func saveCookieInput() {
    do {
      let updated = try store.savePan115CookieFromEditor(cookieInput)
      cookieInput = store.pan115MaskedCookie
      if updated {
        if store.pan115HasCookie {
          feedback = (.success, "已保存 115 Cookie，建议点击「检测状态」验证有效性")
        } else {
          feedback = (.info, "已清空 115 Cookie")
        }
      } else {
        feedback = (.info, "检测到输入仍为脱敏文本（***），未覆盖现有真实 Cookie")
      }
    } catch {
      feedback = (.error, store.humanReadableError(error))
    }
  }
}
