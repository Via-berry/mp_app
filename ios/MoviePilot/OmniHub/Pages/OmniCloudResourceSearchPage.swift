import OmniHubKit
import SwiftUI

/// 独立「网盘资源搜索页」：整合 PanSou 多渠道直搜与癫影 115 关键词下钻检索，挂载于「更多 → 资源与媒体流转」。
@MainActor
struct OmniCloudResourceSearchPage: View {
  private enum SearchTab: String, CaseIterable, Identifiable {
    case pansou = "PanSou 网盘搜"
    case dian115 = "癫影 115 影视库"

    var id: String { rawValue }
  }

  @ObservedObject var store: OmniHubStore
  @StateObject private var pansouCoordinator: PansouSearchCoordinator
  @State private var keyword: String
  @State private var activeTab: SearchTab = .pansou

  // 癫影 115 关键词下钻检索状态
  @State private var dianResults: [Dian115SearchResult] = []
  @State private var dianLoading = false
  @State private var dianError: String?

  @State private var feedbackBanner: (tone: OmniHubFeedbackBanner.Tone, message: String)?
  @State private var transferDraft: Pan115TransferDraft?
  @State private var showsSettings = false
  @State private var containerWidth: CGFloat = 0

  init(initialKeyword: String? = nil, store: OmniHubStore = .shared) {
    self.store = store
    _pansouCoordinator = StateObject(wrappedValue: PansouSearchCoordinator(store: store))
    _keyword = State(
      initialValue: initialKeyword?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
  }

  var body: some View {
    let width = OmniHubTheme.resolvedContainerWidth(containerWidth)
    ZStack {
      OmniHubBackground()
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          searchHeaderCard
          channelModeBar

          if let feedbackBanner {
            OmniHubFeedbackBanner(tone: feedbackBanner.tone, message: feedbackBanner.message) {
              self.feedbackBanner = nil
            }
          }

          switch activeTab {
          case .pansou:
            PansouResultListSection(
              coordinator: pansouCoordinator,
              onTransfer: { item in
                transferDraft = PansouSearchCoordinator.makeTransferDraft(for: item)
              },
              onCopyFeedback: { msg in
                feedbackBanner = (.success, msg)
              },
              onProbeError: { err in
                feedbackBanner = (.warning, store.humanReadableError(err))
              },
              onRetry: {
                Task { await executeActiveSearch(refresh: false) }
              }
            )
          case .dian115:
            dian115Section
          }
        }
        .frame(maxWidth: OmniHubTheme.isIPad ? 1020 : 840)
        .padding(.horizontal, OmniHubTheme.horizontalMargin(for: width))
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
      }
      .omniTrackContainerWidth($containerWidth)
      .scrollIndicators(.hidden)
      .refreshable {
        await executeActiveSearch(refresh: true)
      }
      .omniSoftTopScrollEdge()
    }
    .navigationTitle("网盘资源搜索")
    .navigationBarTitleDisplayMode(.inline)
    .omniTopNavigationBar()
    .toolbar {
      ToolbarItem(placement: .topBarTrailing) {
        Button {
          showsSettings = true
        } label: {
          Image(systemName: "gearshape")
        }
        .tint(.primary)
        .accessibilityLabel("OmniHub 设置")
      }
    }
    .task {
      let initial = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
      if !initial.isEmpty && pansouCoordinator.response == nil {
        await executeActiveSearch(refresh: false)
      }
    }
    .sheet(isPresented: $showsSettings) {
      NavigationStack {
        OmniHubSettingsPage(store: store)
      }
      .omniGlassSheet()
      .omniAdaptiveSheetSizing()
    }
    .sheet(item: $transferDraft) { draft in
      Pan115TransferConfirmSheet(draft: draft, store: store) { message in
        feedbackBanner = (.success, message)
      }
      .omniGlassSheet()
      .omniAdaptiveSheetSizing()
    }
  }

  // MARK: - 顶部搜索栏与模式切换

  private var searchHeaderCard: some View {
    OmniHubPanel(padding: 14) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 10) {
          Image(systemName: "magnifyingglass")
            .foregroundStyle(.secondary)
          TextField("输入影视名称或关键词搜索网盘资源…", text: $keyword)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.search)
            .onSubmit {
              Task { await executeActiveSearch(refresh: false) }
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
            Task { await executeActiveSearch(refresh: false) }
          }
          .buttonStyle(.borderedProminent)
          .tint(OmniHubTheme.accentColor)
          .disabled(keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }

        HStack(spacing: 8) {
          OmniHubBadge(
            "115: \(store.pan115UidSummary)",
            tint: store.pan115Status == .online ? OmniHubTheme.success : OmniHubTheme.info
          )
          if store.dian115Status.isAuthenticated {
            OmniHubBadge("癫影积分: \(store.dian115Status.points)", tint: OmniHubTheme.brand)
          }
          Spacer()
          Button("配置 Host") {
            showsSettings = true
          }
          .font(.caption.weight(.semibold))
        }
      }
    }
  }

  private var channelModeBar: some View {
    HStack(spacing: 8) {
      ForEach(SearchTab.allCases) { tab in
        Button {
          activeTab = tab
          let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
          if !trimmed.isEmpty {
            Task {
              if tab == .pansou && pansouCoordinator.response == nil {
                await pansouCoordinator.search(keyword: trimmed, refresh: false)
              } else if tab == .dian115 && dianResults.isEmpty {
                await searchDian115(keyword: trimmed)
              }
            }
          }
        } label: {
          OmniHubPill(
            tab.rawValue,
            symbol: tab == .pansou ? "cloud.fill" : "film.stack",
            isSelected: activeTab == tab
          )
        }
        .buttonStyle(.plain)
      }
    }
  }

  // MARK: - 癫影 115 关键词下钻视图区

  @ViewBuilder
  private var dian115Section: some View {
    if dianLoading && dianResults.isEmpty {
      OmniHubPanel(padding: 18) {
        HStack(spacing: 12) {
          ProgressView()
          Text("正在检索癫影 115 影视库…")
            .font(.subheadline)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    } else if let dianError, dianResults.isEmpty {
      OmniHubPanel(padding: 18) {
        VStack(alignment: .leading, spacing: 10) {
          Label("癫影检索失败", systemImage: "exclamationmark.triangle.fill")
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(OmniHubTheme.warning)
          Text(dianError)
            .font(.footnote)
            .foregroundStyle(.secondary)
          Button("重试") {
            Task { await executeActiveSearch(refresh: false) }
          }
          .buttonStyle(.borderedProminent)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    } else if dianResults.isEmpty {
      OmniHubPanel(padding: 18) {
        VStack(alignment: .leading, spacing: 6) {
          Label("癫影 115 关键词下钻", systemImage: "magnifyingglass")
            .font(.subheadline.weight(.semibold))
          Text("输入片名匹配 TMDB 作品后，点选即可进入该作品的癫影 115 分享解锁列表。")
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
      }
    } else {
      LazyVStack(spacing: 11) {
        ForEach(dianResults) { media in
          NavigationLink {
            Dian115ShareView(
              context: OmniHubMediaContext(
                title: media.title,
                originalTitle: media.originalTitle,
                tmdbId: media.tmdbId,
                mediaType: media.mediaType,
                year: media.year,
                posterUrl: media.posterUrl
              ),
              store: store
            )
          } label: {
            dianMediaRowCard(media)
          }
          .buttonStyle(.plain)
        }
      }
    }
  }

  private func dianMediaRowCard(_ media: Dian115SearchResult) -> some View {
    OmniHubPanel(padding: 12) {
      HStack(alignment: .top, spacing: 12) {
        posterThumbnail(urlString: media.posterUrl)
        VStack(alignment: .leading, spacing: 5) {
          HStack(spacing: 6) {
            Text(media.title)
              .font(.subheadline.weight(.semibold))
              .foregroundStyle(.primary)
              .lineLimit(2)
            Spacer(minLength: 4)
            Image(systemName: "chevron.right")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)
          }
          if let original = media.originalTitle, !original.isEmpty, original != media.title {
            Text(original)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          HStack(spacing: 6) {
            OmniHubBadge(
              OmniHubMediaContext.normalizeMediaType(media.mediaType) == "tv" ? "剧集" : "电影",
              tint: OmniHubTheme.info
            )
            if let year = media.year, !year.isEmpty {
              OmniHubBadge(year)
            }
            if let rating = media.voteAverage, rating > 0 {
              OmniHubBadge(String(format: "★ %.1f", rating), tint: OmniHubTheme.warning)
            }
          }
          if let overview = media.overview, !overview.isEmpty {
            Text(overview)
              .font(.caption2)
              .foregroundStyle(.secondary)
              .lineLimit(2)
          }
        }
      }
    }
  }

  private func posterThumbnail(urlString: String?) -> some View {
    Group {
      if let urlString, let url = URL(string: urlString) {
        AsyncImage(url: url) { phase in
          switch phase {
          case .success(let image):
            image
              .resizable()
              .scaledToFill()
          default:
            posterPlaceholder
          }
        }
      } else {
        posterPlaceholder
      }
    }
    .frame(width: 64, height: 92)
    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
  }

  private var posterPlaceholder: some View {
    RoundedRectangle(cornerRadius: 10, style: .continuous)
      .fill(OmniHubTheme.fieldFill)
      .overlay {
        Image(systemName: "film")
          .foregroundStyle(.secondary)
      }
  }

  // MARK: - 搜索执行

  private func executeActiveSearch(refresh: Bool) async {
    let trimmed = keyword.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmed.isEmpty else { return }

    switch activeTab {
    case .pansou:
      await pansouCoordinator.search(keyword: trimmed, refresh: refresh)
    case .dian115:
      await searchDian115(keyword: trimmed)
    }
  }

  private func searchDian115(keyword: String) async {
    dianLoading = true
    dianError = nil
    defer { dianLoading = false }

    do {
      let resp = try await store.dian115Client.search(query: keyword, page: 1)
      dianResults = resp.results
    } catch {
      dianError = store.humanReadableError(error)
    }
  }
}
