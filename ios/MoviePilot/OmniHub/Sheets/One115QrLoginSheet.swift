import CoreImage
import CoreImage.CIFilterBuiltins
import OmniHubKit
import SwiftUI
import UIKit

/// 115 扫码登录弹层：支持 4 种设备身份、CoreImage 二维码生成、120s TTL（最多 3 次自动刷新）、500ms 轮询及 `scenePhase` 切回前台补查。
@MainActor
struct One115QrLoginSheet: View {
  @ObservedObject var store: OmniHubStore
  let onLoginSuccess: @MainActor () -> Void

  @Environment(\.dismiss) private var dismiss
  @Environment(\.scenePhase) private var scenePhase

  @State private var selectedDeviceType: Pan115DeviceType
  @State private var stateMachine: One115QrLoginStateMachine
  @State private var currentState: One115QrLoginState = .idle
  @State private var qrImage: UIImage?
  @State private var lastQrUrl: String = ""
  @State private var remainingSeconds: Int = Int(One115QrToken.officialTTLSeconds)
  @State private var sessionRevision: Int = 0
  @State private var savedNotice: String?

  init(
    store: OmniHubStore = .shared,
    onLoginSuccess: @escaping @MainActor () -> Void = {}
  ) {
    self.store = store
    self.onLoginSuccess = onLoginSuccess
    let initialDevice = store.deviceType
    _selectedDeviceType = State(initialValue: initialDevice)
    _stateMachine = State(
      initialValue: One115QrLoginStateMachine(
        client: store.qrLoginClient,
        deviceType: initialDevice
      )
    )
  }

  var body: some View {
    NavigationStack {
      ZStack {
        OmniHubBackground()
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            devicePickerCard
            qrCodeCard
            if let savedNotice {
              OmniHubFeedbackBanner(tone: .success, message: savedNotice)
            }
          }
          .padding(OmniHubTheme.defaultMargin)
        }
        .scrollIndicators(.hidden)
      }
      .navigationTitle("115 扫码登录")
      .navigationBarTitleDisplayMode(.inline)
      .omniTopNavigationBar()
      .toolbar {
        ToolbarItem(placement: .cancellationAction) {
          Button("关闭") {
            dismiss()
          }
        }
        ToolbarItem(placement: .topBarTrailing) {
          Button {
            restartSession()
          } label: {
            Image(systemName: "arrow.clockwise")
          }
          .tint(.primary)
          .accessibilityLabel("刷新二维码")
        }
      }
    }
    .task(id: sessionRevision) {
      await runPollingLoop()
    }
    .onChange(of: scenePhase) { newPhase in
      if newPhase == .active {
        Task {
          let updated = await stateMachine.handleSceneDidBecomeActive()
          await applyState(updated)
        }
      }
    }
  }

  private var devicePickerCard: some View {
    OmniHubPanel(padding: 14) {
      VStack(alignment: .leading, spacing: 8) {
        Text("登录设备身份")
          .font(.subheadline.weight(.semibold))
        Picker("登录设备身份", selection: $selectedDeviceType) {
          ForEach(Pan115DeviceType.allCases, id: \.rawValue) { device in
            Text(deviceLabel(device)).tag(device)
          }
        }
        .pickerStyle(.segmented)
        .onChange(of: selectedDeviceType) { newValue in
          store.settingsStore.deviceType = newValue
          store.reloadSettingsFromStore()
          Task {
            await stateMachine.setDeviceType(newValue)
          }
        }
        Text("仅写入独立 115 Keychain，不与 MoviePilot 主会话共享任何凭证。")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
  }

  private var qrCodeCard: some View {
    OmniHubPanel(padding: 18) {
      VStack(spacing: 14) {
        switch currentState {
        case .idle, .loadingToken:
          ProgressView("正在获取 115 登录二维码…")
            .frame(maxWidth: .infinity, minHeight: 220)

        case .polling(_, let qrStatus, let refreshCount):
          if let qrImage {
            Image(uiImage: qrImage)
              .interpolation(.none)
              .resizable()
              .scaledToFit()
              .frame(width: 210, height: 210)
              .padding(12)
              .background(Color.white, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
          }

          HStack(spacing: 8) {
            OmniHubBadge(
              qrStatus == .scanned ? "已扫码，请在 115 App 确认" : "等待扫码",
              tint: qrStatus == .scanned ? OmniHubTheme.success : OmniHubTheme.info,
              filled: qrStatus == .scanned
            )
            OmniHubBadge("剩余 \(remainingSeconds)s")
            if refreshCount > 0 {
              OmniHubBadge("自动刷新 \(refreshCount)/\(One115QrToken.maxAutoRefreshCount)")
            }
          }

          Text("请使用手机端 115 App 扫描上方二维码；切回 App 时会自动补查确认结果。")
            .font(.caption)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)

        case .exchangingCookie:
          VStack(spacing: 12) {
            ProgressView()
            Text("已确认授权，正在换取 115 Cookie…")
              .font(.subheadline)
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, minHeight: 200)

        case .confirmed(let result):
          VStack(spacing: 10) {
            Image(systemName: "checkmark.circle.fill")
              .font(.system(size: 42))
              .foregroundStyle(OmniHubTheme.success)
            Text("115 登录成功")
              .font(.headline)
            Text(Pan115KeychainStore.maskedUIDSummary(from: result.cookieString))
              .font(.caption.monospaced())
              .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, minHeight: 200)

        case .failed(let error):
          VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle.fill")
              .font(.system(size: 36))
              .foregroundStyle(OmniHubTheme.warning)
            Text(store.humanReadableError(error))
              .font(.footnote)
              .foregroundStyle(.secondary)
              .multilineTextAlignment(.center)
            OmniHubPrimaryButton("重新获取二维码", symbol: "arrow.clockwise") {
              restartSession()
            }
          }
          .frame(maxWidth: .infinity, minHeight: 200)
        }
      }
      .frame(maxWidth: .infinity)
    }
  }

  private func deviceLabel(_ type: Pan115DeviceType) -> String {
    switch type {
    case .web: return "网页"
    case .ios: return "iOS"
    case .android: return "安卓"
    case .tv: return "TV"
    }
  }

  private func restartSession() {
    qrImage = nil
    lastQrUrl = ""
    savedNotice = nil
    sessionRevision &+= 1
  }

  private func runPollingLoop() async {
    await stateMachine.setDeviceType(selectedDeviceType)
    let started = await stateMachine.start()
    await applyState(started)

    while !Task.isCancelled {
      switch currentState {
      case .polling(let token, _, _):
        let elapsed = Date().timeIntervalSince(token.fetchedAt)
        remainingSeconds = max(0, Int(One115QrToken.officialTTLSeconds - elapsed))
        try? await Task.sleep(for: One115QrLoginClient.pollInterval)
        guard !Task.isCancelled else { return }
        let next = await stateMachine.pollOnce()
        await applyState(next)
      case .confirmed, .failed:
        return
      case .idle, .loadingToken, .exchangingCookie:
        try? await Task.sleep(for: .milliseconds(250))
      }
    }
  }

  private func applyState(_ state: One115QrLoginState) async {
    currentState = state
    switch state {
    case .polling(let token, _, _):
      let elapsed = Date().timeIntervalSince(token.fetchedAt)
      remainingSeconds = max(0, Int(One115QrToken.officialTTLSeconds - elapsed))
      let qrUrl = token.qrContentUrl
      if qrUrl != lastQrUrl {
        lastQrUrl = qrUrl
        qrImage = Self.generateQRCode(from: qrUrl)
      }
    case .confirmed(let result):
      do {
        _ = try store.saveVerifiedPan115Cookie(result.cookieString)
        savedNotice = "115 凭证已加密写入独立 Keychain（\(store.pan115UidSummary)）"
        try? await Task.sleep(for: .milliseconds(500))
        onLoginSuccess()
        dismiss()
      } catch {
        currentState = .failed(.loginRejected(store.humanReadableError(error)))
      }
    default:
      break
    }
  }

  private static func generateQRCode(from text: String) -> UIImage? {
    let context = CIContext()
    let filter = CIFilter.qrCodeGenerator()
    filter.message = Data(text.utf8)
    filter.correctionLevel = "M"
    guard let output = filter.outputImage else { return nil }
    let scaled = output.transformed(by: CGAffineTransform(scaleX: 10, y: 10))
    guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
    return UIImage(cgImage: cgImage)
  }
}
