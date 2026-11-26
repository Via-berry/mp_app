import Combine
import OmniHubKit
import SwiftUI

/// PanSou 检索与 115 快照测容共享状态控制器（供全屏页与独立网盘资源搜索页复用）。
@MainActor
final class PansouSearchCoordinator: ObservableObject {
  @Published var selectedChannel: PansouItemType?
  @Published private(set) var response: PansouSearchResponse?
  @Published private(set) var snapResults: [String: Pan115ShareSnapInfo] = [:]
  @Published private(set) var isProbingSnaps = false
  @Published private(set) var isLoading = false
  @Published var errorMessage: String?

  private let store: OmniHubStore

  init(store: OmniHubStore) {
    self.store = store
  }

  var displayedItems: [PansouItem] {
    guard let response else { return [] }
    if let selectedChannel {
      return response.groupedByType[selectedChannel] ?? []
    }
    return response.items
  }

  func search(keyword: String, refresh: Bool) async {
    let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }

    isLoading = true
    errorMessage = nil
    defer { isLoading = false }

    do {
      let result = try await store.pansouClient.search(keyword: trimmed, refresh: refresh)
      response = result
      if let selectedChannel, result.groupedByType[selectedChannel]?.isEmpty ?? true {
        self.selectedChannel = nil
      }
      await probePan115Snaps(items: result.groupedByType[.pan115] ?? [])
    } catch {
      errorMessage = store.humanReadableError(error)
    }
  }

  func probeSingleSnap(for item: PansouItem) async throws {
    guard let parsed = OfflineUrlValidator.extractShareCode(from: item.url) else { return }
    let pwd = item.password.isEmpty ? parsed.receiveCode : item.password
    let info = try await store.pansouClient.fetchShareSnap(
      shareCode: parsed.shareCode,
      receiveCode: pwd.isEmpty ? nil : pwd
    )
    snapResults[parsed.shareCode] = info
  }

  private func probePan115Snaps(items: [PansouItem]) async {
    let targets: [(shareCode: String, receiveCode: String?)] = items.prefix(15).compactMap { item in
      guard let parsed = OfflineUrlValidator.extractShareCode(from: item.url) else { return nil }
      let pwd = item.password.isEmpty ? parsed.receiveCode : item.password
      return (parsed.shareCode, pwd.isEmpty ? nil : pwd)
    }
    guard !targets.isEmpty else { return }
    isProbingSnaps = true
    defer { isProbingSnaps = false }
    let probed = await store.pansouClient.probeShareSnapshots(targets)
    for (code, info) in probed {
      snapResults[code] = info
    }
  }

  static func channelShortName(_ type: PansouItemType) -> String {
    switch type {
    case .pan115: return "115"
    case .quark: return "夸克"
    case .aliyun: return "阿里"
    case .baidu: return "百度"
    case .xunlei: return "迅雷"
    case .uc: return "UC"
    case .tianyi: return "天翼"
    case .pan123: return "123"
    case .magnet: return "磁力"
    case .ed2k: return "电驴"
    default: return type.rawValue
    }
  }

  static func makeTransferDraft(
    for item: PansouItem,
    contextMediaType: String? = nil
  ) -> Pan115TransferDraft {
    let inferredType = contextMediaType ?? (item.metadata.season != nil ? "tv" : "movie")
    if item.type == .pan115 {
      return Pan115TransferDraft(
        title: item.metadata.cleanTitle.isEmpty ? item.url : item.metadata.cleanTitle,
        mediaType: inferredType,
        shareItem: nil,
        shareUrl: item.url,
        receiveCode: item.password.isEmpty ? nil : item.password,
        magnetUrl: nil,
        magnetUrls: []
      )
    } else {
      // 严禁把 `item.urls` 喂给离线下载采集器，仅读取协议隔离的 `item.magnetUrl`。
      let safeMagnet = item.magnetUrl
      return Pan115TransferDraft(
        title: item.metadata.cleanTitle.isEmpty ? item.url : item.metadata.cleanTitle,
        mediaType: inferredType,
        shareItem: nil,
        shareUrl: nil,
        receiveCode: nil,
        magnetUrl: safeMagnet,
        magnetUrls: safeMagnet.map { [$0] } ?? []
      )
    }
  }
}

/// PanSou 多渠道网盘聚合搜索与 115 免登快照测容页面；支持独立全屏推入与内嵌复用。
@MainActor
struct PansouShareView: View {
  let context: OmniHubMediaContext?
  @ObservedObject var store: OmniHubStore
  let showsInlineSearchBar: Bool
  let embeddedMode: Bool

  @StateObject private var coordinator: PansouSearchCoordinator
  @State private var keyword: String
  @State private var feedbackBanner: (tone: OmniHubFeedbackBanner.Tone, message: String)?
  @State private var transferDraft: Pan115TransferDraft?
  @State private var containerWidth: CGFloat = 0

  /// 从影视详情三渠道 Sheet 推入的全屏构造器。
  init(context: OmniHubMediaContext, store: OmniHubStore = .shared) {
    self.context = context
    self.store = store
    self.showsInlineSearchBar = true
    self.embeddedMode = false
    _coordinator = StateObject(wrappedValue: PansouSearchCoordinator(store: store))
    _keyword = State(initialValue: context.preferredKeyword)
  }

  /// 供关键词直搜或内嵌使用的构造器。
  init(
    initialKeyword: String,
    store: OmniHubStore = .shared,
    embeddedMode: Bool = false
  ) {
    self.context = nil
    self.store = store
    self.showsInlineSearchBar = !embeddedMode
    self.embeddedMode = embeddedMode
    _coordinator = StateObject(wrappedValue: PansouSearchCoordinator(store: store))
    _keyword = State(initialValue: initialKeyword.trimmingCharacters(in: .whitespacesAndNewlines))
  }

  var body: some View {
    let width = OmniHubTheme.resolvedContainerWidth(containerWidth)
    ZStack {
      OmniHubBackground()
      ScrollView {
        VStack(alignment: .leading, spacing: 12) {
          if showsInlineSearchBar {
            searchBarCard
          }

          if let feedbackBanner {
            OmniHubFeedbackBanner(tone: feedbackBanner.tone, message: feedbackBanner.message) {
              self.feedbackBanner = nil
            }
          }

          PansouResultListSection(
            coordinator: coordinator,
            onTransfer: { item in
              transferDraft = PansouSearchCoordinator.makeTransferDraft(
                for: item,
                contextMediaType: context?.mediaType
              )
            },
            onCopyFeedback: { msg in
              feedbackBanner = (.success, msg)
            },
            onProbeError: { err in
              feedbackBanner = (.warning, store.humanReadableError(err))
            },
            onRetry: {
              Task { await coordinator.search(keyword: keyword, refresh: false) }
            }
          )
        }
        .frame(maxWidth: OmniHubTheme.isIPad ? 1000 : 840)
        .padding(.horizontal, OmniHubTheme.horizontalMargin(for: width))
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
      }
      .omniTrackContainerWidth($containerWidth)
      .scrollIndicators(.hidden)
      .refreshable {
        await coordinator.search(keyword: keyword, refresh: true)
      }
      .omniSoftTopScrollEdge()
    }
    .navigationTitle(navigationTitle)
    .navigationBarTitleDisplayMode(.inline)
    .omniTopNavigationBar()
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          Task { await coordinator.search(keyword: keyword, refresh: true) }
        } label: {
          Image(systemName: "arrow.clockwise")
        }
        .tint(.primary)
        .disabled(
          coordinator.isLoading || keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        )
        .accessibilityLabel("强制刷新 PanSou 搜索")
      }
    }
    .task {
      let initial = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
      if !initial.isEmpty && coordinator.response == nil {
        await coordinator.search(keyword: initial, refresh: false)
      }
    }
    .sheet(item: $transferDraft) { draft in
      Pan115TransferConfirmSheet(draft: draft, store: store) { message in
        feedbackBanner = (.success, message)
      }
      .omniGlassSheet()
      .omniAdaptiveSheetSizing()
    }
  }

  private var navigationTitle: String {
    if let context, !context.preferredKeyword.isEmpty {
      return "\(context.preferredKeyword) · PanSou"
    }
    return "PanSou 网盘搜"
  }

  private var searchBarCard: some View {
    OmniHubPanel(padding: 12) {
      HStack(spacing: 10) {
        Image(systemName: "magnifyingglass")
          .foregroundStyle(.secondary)
        TextField("搜索片名、关键词…", text: $keyword)
          .textInputAutocapitalization(.never)
          .autocorrectionDisabled()
          .submitLabel(.search)
          .onSubmit {
            Task { await coordinator.search(keyword: keyword, refresh: false) }
          }
        if !keyword.isEmpty {
          Button {
            keyword = ""
          } label: {
            Image(systemName: "xmark.circle.fill")
              .foregroundStyle(.secondary)
          }
          .buttonStyle(.plain)
        }
        Button("搜索") {
          Task { await coordinator.search(keyword: keyword, refresh: false) }
        }
        .buttonStyle(.borderedProminent)
        .tint(OmniHubTheme.accentColor)
        .disabled(
          keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || coordinator.isLoading
        )
      }
    }
  }
}

/// 共享的 PanSou 渠道过滤条与结果列表视图。
@MainActor
struct PansouResultListSection: View {
  @ObservedObject var coordinator: PansouSearchCoordinator
  let onTransfer: (PansouItem) -> Void
  let onCopyFeedback: (String) -> Void
  let onProbeError: (Error) -> Void
  let onRetry: () -> Void

  var body: some View {
    if let response = coordinator.response, !response.orderedChannels.isEmpty {
      ScrollView(.horizontal, showsIndicators: false) {
        HStack(spacing: 8) {
          Button {
            coordinator.selectedChannel = nil
          } label: {
            OmniHubPill(
              "全部 (\(response.items.count))",
              isSelected: coordinator.selectedChannel == nil
            )
          }
          .buttonStyle(.plain)

          ForEach(response.orderedChannels, id: \.rawValue) { channel in
            let count = response.groupedByType[channel]?.count ?? 0
            Button {
              coordinator.selectedChannel = channel
            } label: {
              OmniHubPill(
                "\(PansouSearchCoordinator.channelShortName(channel)) (\(count))",
                isSelected: coordinator.selectedChannel == channel
              )
            }
            .buttonStyle(.plain)
          }
        }
      }
    }

    if coordinator.isLoading && coordinator.response == nil {
      OmniHubPanel(padding: 18) {
        HStack(spacing: 12) {
          ProgressView()
          Text("正在检索 PanSou 多渠道网盘资源…")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    } else if let error = coordinator.errorMessage, coordinator.response == nil {
      OmniHubPanel(padding: 18) {
        VStack(alignment: .leading, spacing: 10) {
          Label("PanSou 检索失败", systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(OmniHubTheme.warning)
          Text(error)
            .font(.footnote)
            .foregroundStyle(.secondary)
          Button("重试", action: onRetry)
            .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    } else if let response = coordinator.response {
      if coordinator.displayedItems.isEmpty {
        OmniHubPanel(padding: 18) {
          VStack(alignment: .leading, spacing: 6) {
            Label("暂无匹配网盘资源", systemImage: "tray")
              .font(.subheadline.weight(.semibold))
            Text(
              response.items.isEmpty
                ? "请尝试更换关键词或开启强制刷新。"
                : "当前渠道下无结果，可切换上方网盘标签。"
            )
            .font(.footnote)
            .foregroundStyle(.secondary)
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }
      } else {
        LazyVStack(spacing: 11) {
          ForEach(coordinator.displayedItems) { item in
            let snapCode = OfflineUrlValidator.extractShareCode(from: item.url)?.shareCode
            let snapInfo = snapCode.flatMap { coordinator.snapResults[$0] }
            PansouShareCard(
              item: item,
              snapInfo: snapInfo,
              isProbingSnap: coordinator.isProbingSnaps && item.type == .pan115 && snapInfo == nil,
              onProbeSnap: {
                Task {
                  do {
                    try await coordinator.probeSingleSnap(for: item)
                  } catch {
                    onProbeError(error)
                  }
                }
              },
              onTransfer: {
                onTransfer(item)
              },
              onCopyFeedback: onCopyFeedback
            )
          }
        }
      }
    } else {
      OmniHubPanel(padding: 18) {
        VStack(alignment: .leading, spacing: 6) {
          Label("PanSou 聚合网盘搜", systemImage: "magnifyingglass")
            .font(.subheadline.weight(.semibold))
          Text("输入片名即可同时检索 115、夸克、阿里云盘、百度网盘、迅雷、UC、天翼、123 云盘、磁力与电驴资源。")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    }
  }
}
