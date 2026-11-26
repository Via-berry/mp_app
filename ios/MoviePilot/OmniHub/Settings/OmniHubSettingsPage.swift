import OmniHubKit
import SwiftUI

/// OmniHub 独立设置页：仅支持本地持久化与癫影 / PanSou Host、Token、115 默认目录及凭证管理，无任何远程配置拉取。
@MainActor
struct OmniHubSettingsPage: View {
  @ObservedObject var store: OmniHubStore

  @State private var dian115HostInput: String
  @State private var pansouHostInput: String
  @State private var pansouTokenInput: String
  @State private var movieCidInput: String
  @State private var tvCidInput: String
  @State private var deviceTypeInput: Pan115DeviceType

  @State private var isCheckingHealth = false
  @State private var healthSummary: String?
  @State private var feedback: (tone: OmniHubFeedbackBanner.Tone, message: String)?
  @State private var showsQrLoginSheet = false
  @State private var showsCookieSheet = false
  @State private var showsDianAuthSheet = false
  @State private var showsResetConfirm = false
  @State private var containerWidth: CGFloat = 0

  init(store: OmniHubStore = .shared) {
    self.store = store
    _dian115HostInput = State(initialValue: store.dian115Host)
    _pansouHostInput = State(initialValue: store.pansouHost)
    _pansouTokenInput = State(initialValue: store.pansouBearerToken)
    _movieCidInput = State(initialValue: store.movieCid)
    _tvCidInput = State(initialValue: store.tvCid)
    _deviceTypeInput = State(initialValue: store.deviceType)
  }

  private var hasInsecureDian115: Bool {
    OmniHubSettingsStore.isInsecurePublicHTTP(dian115HostInput)
  }

  private var hasInsecurePansou: Bool {
    OmniHubSettingsStore.isInsecurePublicHTTP(pansouHostInput)
  }

  var body: some View {
    let width = OmniHubTheme.resolvedContainerWidth(containerWidth)
    ZStack {
      OmniHubBackground()
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          if let feedback {
            OmniHubFeedbackBanner(tone: feedback.tone, message: feedback.message) {
              self.feedback = nil
            }
          }

          if hasInsecureDian115 || hasInsecurePansou {
            OmniHubFeedbackBanner(
              tone: .warning,
              message: "检测到公网明文 http:// 地址，建议切换为 HTTPS 反向代理或仅在局域网内网使用。"
            )
          }

          hostsSection
          pan115Section
          dian115AccountSection
          resetSection
        }
        .frame(maxWidth: OmniHubTheme.isIPad ? 840 : 740, alignment: .leading)
        .padding(.horizontal, OmniHubTheme.horizontalMargin(for: width))
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
      }
      .omniTrackContainerWidth($containerWidth)
      .scrollIndicators(.hidden)
      .omniSoftTopScrollEdge()
    }
    .navigationTitle("OmniHub 网盘设置")
    .navigationBarTitleDisplayMode(.inline)
    .omniTopNavigationBar()
    .task {
      await store.refreshDian115Status()
    }
    .sheet(isPresented: $showsQrLoginSheet) {
      One115QrLoginSheet(store: store) {
        feedback = (.success, "115 扫码登录成功，凭证已安全写入独立 Keychain")
      }
      .omniGlassSheet()
      .omniAdaptiveSheetSizing()
    }
    .sheet(isPresented: $showsCookieSheet) {
      Pan115CookieManageSheet(store: store)
        .omniGlassSheet()
        .omniAdaptiveSheetSizing()
    }
    .sheet(isPresented: $showsDianAuthSheet) {
      Dian115AuthWebSheet(store: store) {
        feedback = (.success, "癫影登录会话已更新")
      }
      .omniGlassSheet()
      .omniAdaptiveSheetSizing()
    }
    .alert("恢复默认配置", isPresented: $showsResetConfirm) {
      Button("恢复默认", role: .destructive) {
        store.resetSettingsToDefaults()
        syncInputsFromStore()
        feedback = (.info, "已恢复默认癫影 / PanSou 地址与 115 目录 CID")
      }
      Button("取消", role: .cancel) {}
    } message: {
      Text("将把癫影 Host、PanSou Host 与 115 默认目录 CID 恢复为默认值，不会清除已登录的 115 Keychain Cookie。")
    }
  }

  // MARK: - 服务端 Host 编辑（纯本地持久化）

  private var hostsSection: some View {
    OmniHubPanel(padding: 16) {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Label("服务端 Host 配置", systemImage: "network")
            .font(.subheadline.weight(.semibold))
          Spacer()
          OmniHubBadge("仅本地持久化", tint: OmniHubTheme.info)
        }

        VStack(alignment: .leading, spacing: 6) {
          Text("癫影网关 Host")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          TextField(OmniHubSettingsStore.defaultDian115Host, text: $dian115HostInput)
            .font(.footnote.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .omniInputFieldStyle()
        }

        VStack(alignment: .leading, spacing: 6) {
          Text("PanSou 服务 Host")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          TextField(OmniHubSettingsStore.defaultPansouHost, text: $pansouHostInput)
            .font(.footnote.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .keyboardType(.URL)
            .omniInputFieldStyle()
        }

        VStack(alignment: .leading, spacing: 6) {
          Text("PanSou Bearer Token（可选）")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          SecureField("留空表示无鉴权访问", text: $pansouTokenInput)
            .font(.footnote.monospaced())
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .omniInputFieldStyle()
        }

        if let healthSummary {
          Text(healthSummary)
            .font(.caption)
            .foregroundStyle(.secondary)
        }

        HStack(spacing: 10) {
          Button {
            Task { await checkServicesHealth() }
          } label: {
            HStack(spacing: 6) {
              if isCheckingHealth {
                ProgressView().controlSize(.small)
              } else {
                Image(systemName: "heart.text.square")
              }
              Text("连通性测试")
            }
            .font(.caption.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
          }
          .buttonStyle(.bordered)
          .disabled(isCheckingHealth)

          OmniHubPrimaryButton("保存配置", symbol: "checkmark.circle.fill") {
            saveAllSettings()
          }
        }
      }
    }
  }

  // MARK: - 115 凭证与默认目录

  private var pan115Section: some View {
    OmniHubPanel(padding: 16) {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Label("115 网盘与转存设置", systemImage: "externaldrive.badge.checkmark")
            .font(.subheadline.weight(.semibold))
          Spacer()
          OmniHubBadge(
            store.pan115UidSummary,
            tint: store.pan115Status == .online ? OmniHubTheme.success : OmniHubTheme.info
          )
        }

        HStack(spacing: 10) {
          Button {
            showsQrLoginSheet = true
          } label: {
            Label("115 扫码登录", systemImage: "qrcode.viewfinder")
              .font(.caption.weight(.semibold))
              .frame(maxWidth: .infinity)
              .padding(.vertical, 6)
          }
          .buttonStyle(.borderedProminent)
          .tint(OmniHubTheme.accentColor)

          Button {
            showsCookieSheet = true
          } label: {
            Label("管理 Cookie", systemImage: "key.fill")
              .font(.caption.weight(.semibold))
              .frame(maxWidth: .infinity)
              .padding(.vertical, 6)
          }
          .buttonStyle(.bordered)
        }

        VStack(alignment: .leading, spacing: 6) {
          Text("默认扫码设备身份")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          Picker("默认扫码设备身份", selection: $deviceTypeInput) {
            ForEach(Pan115DeviceType.allCases, id: \.rawValue) { device in
              Text(device.rawValue.uppercased()).tag(device)
            }
          }
          .pickerStyle(.segmented)
        }

        VStack(alignment: .leading, spacing: 6) {
          Text("默认电影目标目录 CID")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          TextField(Pan115Defaults.movieCid, text: $movieCidInput)
            .font(.footnote.monospaced())
            .keyboardType(.numberPad)
            .omniInputFieldStyle()
        }

        VStack(alignment: .leading, spacing: 6) {
          Text("默认剧集目标目录 CID")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
          TextField(Pan115Defaults.tvCid, text: $tvCidInput)
            .font(.footnote.monospaced())
            .keyboardType(.numberPad)
            .omniInputFieldStyle()
        }
      }
    }
  }

  // MARK: - 癫影账号与本地缓存

  private var dian115AccountSection: some View {
    let status = store.dian115Status
    return OmniHubPanel(padding: 16) {
      VStack(alignment: .leading, spacing: 12) {
        HStack {
          Label("癫影账号与本地缓存", systemImage: "person.crop.circle.badge.checkmark")
            .font(.subheadline.weight(.semibold))
          Spacer()
          OmniHubBadge(
            status.isAuthenticated ? "积分 \(status.points)" : "未登录",
            tint: status.isAuthenticated ? OmniHubTheme.success : OmniHubTheme.warning
          )
        }

        HStack(spacing: 10) {
          Button {
            showsDianAuthSheet = true
          } label: {
            Label("授权续期", systemImage: "person.badge.key")
              .font(.caption.weight(.semibold))
              .frame(maxWidth: .infinity)
              .padding(.vertical, 6)
          }
          .buttonStyle(.bordered)

          Button {
            Task {
              _ = await store.performDian115Signin(mode: .normal)
              if let notice = store.dian115SigninNotice {
                feedback = (.info, notice)
              }
            }
          } label: {
            Label("每日签到", systemImage: "calendar.badge.plus")
              .font(.caption.weight(.semibold))
              .frame(maxWidth: .infinity)
              .padding(.vertical, 6)
          }
          .buttonStyle(.bordered)
          .disabled(store.isSigningInDian115 || status.isTodaySigned())
        }

        HStack(spacing: 10) {
          Button {
            store.clearUnlockCache()
            feedback = (.info, "已清空癫影 24 小时解锁缓存")
          } label: {
            Label("清空解锁缓存", systemImage: "trash")
              .font(.caption.weight(.semibold))
              .frame(maxWidth: .infinity)
              .padding(.vertical, 6)
          }
          .buttonStyle(.bordered)

          Button {
            store.pansouClient.clearShareSnapCache()
            feedback = (.info, "已清空 PanSou 115 快照内存缓存")
          } label: {
            Label("清空测容缓存", systemImage: "arrow.triangle.2.circlepath")
              .font(.caption.weight(.semibold))
              .frame(maxWidth: .infinity)
              .padding(.vertical, 6)
          }
          .buttonStyle(.bordered)
        }
      }
    }
  }

  private var resetSection: some View {
    OmniHubPanel(padding: 14) {
      HStack {
        VStack(alignment: .leading, spacing: 2) {
          Text("恢复默认服务地址与目录")
            .font(.subheadline.weight(.medium))
          Text("纯本地配置，无任何远程配置源覆盖")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        Spacer()
        Button("恢复默认", role: .destructive) {
          showsResetConfirm = true
        }
        .buttonStyle(.bordered)
      }
    }
  }

  // MARK: - 动作逻辑

  private func saveAllSettings() {
    store.saveSettings(
      dian115Host: dian115HostInput,
      pansouHost: pansouHostInput,
      pansouBearerToken: pansouTokenInput,
      movieCid: movieCidInput,
      tvCid: tvCidInput,
      deviceType: deviceTypeInput
    )
    syncInputsFromStore()
    feedback = (.success, "OmniHub 本地设置已保存")
  }

  private func syncInputsFromStore() {
    dian115HostInput = store.dian115Host
    pansouHostInput = store.pansouHost
    pansouTokenInput = store.pansouBearerToken
    movieCidInput = store.movieCid
    tvCidInput = store.tvCid
    deviceTypeInput = store.deviceType
  }

  private func checkServicesHealth() async {
    saveAllSettings()
    isCheckingHealth = true
    defer { isCheckingHealth = false }

    async let dianHealth: Result<Dian115HealthResponse, Error> = {
      do { return .success(try await store.dian115Client.health()) } catch {
        return .failure(error)
      }
    }()
    async let pansouHealth: Result<PansouHealthResponse, Error> = {
      do { return .success(try await store.pansouClient.health()) } catch { return .failure(error) }
    }()

    let (dResult, pResult) = await (dianHealth, pansouHealth)
    let dianText: String =
      switch dResult {
      case .success(let resp): resp.isHealthy ? "癫影在线" : "癫影状态异常(\(resp.status))"
      case .failure(let err): "癫影不可达(\(store.humanReadableError(err)))"
      }
    let pansouText: String =
      switch pResult {
      case .success(let resp): resp.isHealthy ? "PanSou 在线" : "PanSou 状态异常"
      case .failure(let err): "PanSou 不可达(\(store.humanReadableError(err)))"
      }
    healthSummary = "\(dianText) · \(pansouText)"
  }
}
