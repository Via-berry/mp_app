import OmniHubKit
import SwiftUI

/// 115 转存确认数据载荷。
struct Pan115TransferDraft: Identifiable, Sendable {
  let id = UUID()
  let title: String
  let mediaType: String
  let shareItem: Dian115ShareItem?
  let shareUrl: String?
  let receiveCode: String?
  let magnetUrl: String?
  let magnetUrls: [String]
}

/// 115 转存确认弹层：自动路由电影/剧集目标目录 CID，执行离线链接防污染预检、网关代理转存与直连兜底。
@MainActor
struct Pan115TransferConfirmSheet: View {
  private enum DirectoryMode: String, CaseIterable, Identifiable {
    case movie = "电影目录"
    case tv = "剧集目录"
    case custom = "自定义 CID"

    var id: String { rawValue }
  }

  let draft: Pan115TransferDraft
  @ObservedObject var store: OmniHubStore
  let onTransferred: @MainActor (String) -> Void

  @Environment(\.dismiss) private var dismiss

  @State private var directoryMode: DirectoryMode
  @State private var customCid: String
  @State private var isSubmitting = false
  @State private var transferResult: Pan115TransferResult?
  @State private var errorMessage: String?
  @State private var requiresRelogin = false
  @State private var showsQrLoginSheet = false
  @State private var showsCookieSheet = false

  init(
    draft: Pan115TransferDraft,
    store: OmniHubStore = .shared,
    onTransferred: @escaping @MainActor (String) -> Void = { _ in }
  ) {
    self.draft = draft
    self.store = store
    self.onTransferred = onTransferred

    let isMovie = Pan115MediaTypeHelper.isMovieType(
      mediaType: draft.mediaType, shareItem: draft.shareItem)
    _directoryMode = State(initialValue: isMovie ? .movie : .tv)
    _customCid = State(initialValue: isMovie ? store.movieCid : store.tvCid)
  }

  private var isShareMode: Bool {
    guard let shareUrl = draft.shareUrl?.trimmingCharacters(in: .whitespacesAndNewlines) else {
      return false
    }
    return !shareUrl.isEmpty
  }

  private var resolvedCid: String {
    switch directoryMode {
    case .movie: return store.movieCid
    case .tv: return store.tvCid
    case .custom:
      let trimmed = customCid.trimmingCharacters(in: .whitespacesAndNewlines)
      return trimmed.isEmpty ? store.movieCid : trimmed
    }
  }

  private var offlinePreview: OfflineUrlCollectionResult? {
    guard !isShareMode else { return nil }
    return OfflineUrlValidator.collectOfflineUrls(
      magnetUrl: draft.magnetUrl,
      magnetUrls: draft.magnetUrls
    )
  }

  var body: some View {
    NavigationStack {
      ZStack {
        OmniHubBackground()
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            resourceSummaryCard
            credentialCard
            targetDirectoryCard

            if let preview = offlinePreview {
              offlineValidationCard(preview)
            }

            if let errorMessage {
              OmniHubFeedbackBanner(
                tone: requiresRelogin ? .warning : .error, message: errorMessage)
            }

            if let transferResult {
              resultCard(transferResult)
            }

            actionButtons
          }
          .padding(OmniHubTheme.defaultMargin)
        }
        .scrollIndicators(.hidden)
      }
      .navigationTitle("确认转存到 115")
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
        requiresRelogin = false
        errorMessage = nil
      }
      .omniGlassSheet()
      .omniAdaptiveSheetSizing()
    }
    .sheet(isPresented: $showsCookieSheet) {
      Pan115CookieManageSheet(store: store)
        .omniGlassSheet()
        .omniAdaptiveSheetSizing()
    }
  }

  private var resourceSummaryCard: some View {
    OmniHubPanel(padding: 14) {
      VStack(alignment: .leading, spacing: 8) {
        HStack(spacing: 6) {
          OmniHubBadge(
            isShareMode ? "115 分享转存" : "115 离线下载",
            tint: isShareMode ? OmniHubTheme.info : OmniHubTheme.brand,
            filled: true
          )
          OmniHubBadge(
            Pan115MediaTypeHelper.isMovieType(
              mediaType: draft.mediaType, shareItem: draft.shareItem)
              ? "识别为电影" : "识别为剧集",
            tint: OmniHubTheme.cyan
          )
        }
        Text(draft.title)
          .font(.subheadline.weight(.semibold))
          .lineLimit(3)
        if let shareUrl = draft.shareUrl, !shareUrl.isEmpty {
          Text(shareUrl)
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }
        if let code = draft.receiveCode, !code.isEmpty {
          OmniHubBadge("提取码: \(code)", tint: OmniHubTheme.warning)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private var credentialCard: some View {
    OmniHubPanel(padding: 14) {
      HStack(spacing: 10) {
        VStack(alignment: .leading, spacing: 3) {
          Text("115 账号凭证")
            .font(.subheadline.weight(.semibold))
          Text(store.pan115UidSummary)
            .font(.caption)
            .foregroundStyle(.secondary)
        }
        Spacer()
        if !store.pan115HasCookie || store.pan115Status == .offline || requiresRelogin {
          Button("扫码更新") {
            showsQrLoginSheet = true
          }
          .buttonStyle(.borderedProminent)
          .controlSize(.small)
        } else {
          Button("管理凭证") {
            showsCookieSheet = true
          }
          .buttonStyle(.bordered)
          .controlSize(.small)
        }
      }
    }
  }

  private var targetDirectoryCard: some View {
    OmniHubPanel(padding: 14) {
      VStack(alignment: .leading, spacing: 10) {
        Text("目标 115 目录")
          .font(.subheadline.weight(.semibold))

        Picker("目标目录", selection: $directoryMode) {
          ForEach(DirectoryMode.allCases) { mode in
            Text(mode.rawValue).tag(mode)
          }
        }
        .pickerStyle(.segmented)

        if directoryMode == .custom {
          TextField("输入 115 文件夹 CID", text: $customCid)
            .font(.caption.monospaced())
            .keyboardType(.numberPad)
            .omniInputFieldStyle()
        } else {
          Text("目标 CID：\(resolvedCid)")
            .font(.caption.monospaced())
            .foregroundStyle(.secondary)
        }
      }
    }
  }

  private func offlineValidationCard(_ report: OfflineUrlCollectionResult) -> some View {
    OmniHubPanel(padding: 12) {
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 6) {
          OmniHubBadge("合法离线 \(report.validUrls.count) 条", tint: OmniHubTheme.success)
          if report.droppedCount > 0 {
            OmniHubBadge("已拦截 \(report.droppedCount) 条异常链接", tint: OmniHubTheme.warning)
          }
        }
        if !report.panShareUrls.isEmpty {
          Text("已自动拦截 \(report.panShareUrls.count) 条网盘分享域名，防止落成无效文件。")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
        if !report.invalidMagnetUrls.isEmpty {
          Text("已过滤 \(report.invalidMagnetUrls.count) 条残缺或非法磁力链接。")
            .font(.caption2)
            .foregroundStyle(.secondary)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func resultCard(_ result: Pan115TransferResult) -> some View {
    OmniHubPanel(padding: 14) {
      VStack(alignment: .leading, spacing: 6) {
        HStack(spacing: 6) {
          Image(systemName: result.success ? "checkmark.circle.fill" : "xmark.circle.fill")
            .foregroundStyle(result.success ? OmniHubTheme.success : OmniHubTheme.danger)
          Text(result.message)
            .font(.subheadline.weight(.semibold))
        }
        HStack(spacing: 6) {
          OmniHubBadge(result.usedDirectFallback ? "115 直连兜底" : "网关代理")
          if result.addedCount > 0 {
            OmniHubBadge("新增 \(result.addedCount)", tint: OmniHubTheme.success)
          }
          if result.alreadyExistsCount > 0 {
            OmniHubBadge("已存在 \(result.alreadyExistsCount)", tint: OmniHubTheme.info)
          }
          if let dropped = result.offlineCollectionReport?.droppedCount, dropped > 0 {
            OmniHubBadge("拦截 \(dropped)", tint: OmniHubTheme.warning)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  @ViewBuilder
  private var actionButtons: some View {
    if let transferResult, transferResult.success {
      OmniHubPrimaryButton("完成", symbol: "checkmark") {
        onTransferred(transferResult.message)
        dismiss()
      }
    } else {
      let offlineEmpty = (!isShareMode && (offlinePreview?.validUrls.isEmpty ?? true))
      OmniHubPrimaryButton(
        isSubmitting ? "正在转存…" : "确认转存到 115",
        symbol: "square.and.arrow.down.on.square"
      ) {
        Task { await performTransfer() }
      }
      .disabled(isSubmitting || !store.pan115HasCookie || offlineEmpty)
    }
  }

  private func performTransfer() async {
    isSubmitting = true
    errorMessage = nil
    requiresRelogin = false
    defer { isSubmitting = false }

    do {
      let result = try await store.performPan115Transfer(
        mediaType: draft.mediaType,
        cidOverride: resolvedCid,
        shareItem: draft.shareItem,
        shareUrl: draft.shareUrl,
        receiveCode: draft.receiveCode,
        magnetUrl: draft.magnetUrl,
        magnetUrls: draft.magnetUrls
      )
      transferResult = result
      if !result.success {
        errorMessage = result.message
      }
    } catch let error as Pan115Error {
      switch error {
      case .missingCookie, .credentialOffline:
        requiresRelogin = true
      default:
        break
      }
      errorMessage = store.humanReadableError(error)
    } catch {
      errorMessage = store.humanReadableError(error)
    }
  }
}
