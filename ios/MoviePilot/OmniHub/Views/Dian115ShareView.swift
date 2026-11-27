import OmniHubKit
import SwiftUI

/// 癫影 115 全屏分享列表与解锁页：支持无 `tmdbId` 片名检索兜底、分季筛选、多维过滤排序、签到续期、Turnstile 人机解锁与 115 转存。
@MainActor
struct Dian115ShareView: View {
  let context: OmniHubMediaContext
  @ObservedObject var store: OmniHubStore

  @State private var resolvedTmdbId: Int?
  @State private var availableSeasons: [Dian115AvailableSeason] = []
  @State private var shares: [Dian115ShareItem] = []
  @State private var filter = Dian115ShareFilterOptions()

  @State private var isLoading = true
  @State private var errorMessage: String?
  @State private var unlockingShareId: String?
  @State private var autoTransferringShareIds: Set<String> = []
  @State private var autoTransferredShareIds: Set<String> = []
  @State private var feedbackBanner: (tone: OmniHubFeedbackBanner.Tone, message: String)?

  @State private var turnstileTarget: TurnstilePendingTarget?
  @State private var transferDraft: Pan115TransferDraft?
  @State private var showsAuthWebSheet = false
  @State private var showsQrLoginSheet = false
  @State private var showsCookieSheet = false
  @State private var containerWidth: CGFloat = 0

  private struct TurnstilePendingTarget: Identifiable {
    let id: String
    let share: Dian115ShareItem
    let tmdbId: Int?
    let mediaType: String
    let season: Int
  }

  init(context: OmniHubMediaContext, store: OmniHubStore = .shared) {
    self.context = context
    self.store = store
    _resolvedTmdbId = State(initialValue: context.tmdbId)
    _filter = State(initialValue: Dian115ShareFilterOptions(season: context.season))
  }

  private var displayedShares: [Dian115ShareItem] {
    filter.apply(to: shares)
  }

  var body: some View {
    let width = OmniHubTheme.resolvedContainerWidth(containerWidth)
    ZStack {
      OmniHubBackground()
      ScrollView {
        VStack(alignment: .leading, spacing: 14) {
          accountStatusCard

          if let feedbackBanner {
            OmniHubFeedbackBanner(tone: feedbackBanner.tone, message: feedbackBanner.message) {
              self.feedbackBanner = nil
            }
          }

          if !availableSeasons.isEmpty {
            seasonFilterBar
          }

          filterControlsBar

          if isLoading && shares.isEmpty {
            loadingCard
          } else if let errorMessage, shares.isEmpty {
            errorCard(errorMessage)
          } else if displayedShares.isEmpty {
            emptyCard
          } else {
            LazyVStack(spacing: 12) {
              ForEach(displayedShares) { item in
                Dian115ShareCard(
                  item: item,
                  cachedUnlock: store.cachedUnlockResult(for: item.id),
                  isUnlocking: unlockingShareId == item.id,
                  onUnlock: {
                    Task { await unlockShare(item, turnstileToken: nil) }
                  },
                  onTransfer: { unlock in
                    presentTransferConfirm(for: item, unlock: unlock)
                  },
                  onCopyFeedback: { msg in
                    feedbackBanner = (.success, msg)
                  }
                )
              }
            }
          }
        }
        .frame(maxWidth: OmniHubTheme.isIPad ? 1000 : 840)
        .padding(.horizontal, OmniHubTheme.horizontalMargin(for: width))
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity)
      }
      .omniTrackContainerWidth($containerWidth)
      .scrollIndicators(.hidden)
      .refreshable {
        await loadAll(refreshStatus: true)
      }
      .omniSoftTopScrollEdge()
    }
    .navigationTitle("\(context.preferredKeyword) · 癫影 115")
    .navigationBarTitleDisplayMode(.inline)
    .omniTopNavigationBar()
    .toolbar {
      ToolbarItemGroup(placement: .topBarTrailing) {
        sortMenu
      }
    }
    .task {
      await loadAll(refreshStatus: true)
    }
    .sheet(item: $turnstileTarget) { target in
      Dian115TurnstileVerifySheet(
        store: store,
        tmdbId: target.tmdbId,
        mediaType: target.mediaType,
        season: target.season,
        onTokenReceived: { token in
          Task { await unlockShare(target.share, turnstileToken: token) }
        },
        onFallbackUnlockSucceeded: {
          Task {
            await handleTurnstileFallbackUnlockSucceeded(for: target.share)
          }
        }
      )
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
    .sheet(isPresented: $showsAuthWebSheet) {
      Dian115AuthWebSheet(store: store) {
        feedbackBanner = (.success, "癫影登录会话已更新")
        Task { await loadAll(refreshStatus: true) }
      }
      .omniGlassSheet()
      .omniAdaptiveSheetSizing()
    }
    .sheet(isPresented: $showsQrLoginSheet) {
      One115QrLoginSheet(store: store) {
        feedbackBanner = (.success, "115 扫码登录成功，凭证已安全保存")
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

  // MARK: - 账号状态与操作条

  private var accountStatusCard: some View {
    let status = store.dian115Status
    let signedToday = status.isTodaySigned()
    return OmniHubPanel(padding: 14) {
      VStack(alignment: .leading, spacing: 10) {
        HStack(spacing: 8) {
          Circle()
            .fill(status.isAuthenticated ? OmniHubTheme.success : OmniHubTheme.warning)
            .frame(width: 8, height: 8)
          Text(status.isAuthenticated ? (status.account?.nickname ?? "癫影已授权") : "癫影未登录")
            .font(.subheadline.weight(.semibold))
          if status.isVip {
            OmniHubBadge("VIP", tint: OmniHubTheme.warning, filled: true)
          }
          Spacer()
          OmniHubBadge("积分 \(status.points)", tint: OmniHubTheme.info)
        }

        if let consecutive = status.account?.consecutiveSignin, consecutive > 0 {
          Text("已连续签到 \(consecutive) 天 · \(signedToday ? "今日已签到" : "今日未签到")")
            .font(.caption)
            .foregroundStyle(.secondary)
        } else if let statusErr = store.dian115StatusError {
          Text(statusErr)
            .font(.caption)
            .foregroundStyle(OmniHubTheme.warning)
        }

        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 8) {
            Button {
              Task {
                await store.performDian115Signin(mode: .normal)
                if let notice = store.dian115SigninNotice {
                  feedbackBanner = (.info, notice)
                }
              }
            } label: {
              Label(
                signedToday ? "今日已签" : "普通签到",
                systemImage: signedToday ? "checkmark.circle.fill" : "calendar.badge.plus"
              )
              .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .disabled(store.isSigningInDian115 || signedToday)

            Button {
              Task {
                await store.performDian115Signin(mode: .lucky)
                if let notice = store.dian115SigninNotice {
                  feedbackBanner = (.info, notice)
                }
              }
            } label: {
              Label("手气签到", systemImage: "sparkles")
                .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
            .disabled(store.isSigningInDian115 || signedToday)

            Button {
              showsAuthWebSheet = true
            } label: {
              Label("授权续期", systemImage: "person.badge.key")
                .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)

            Button {
              if store.pan115HasCookie {
                showsCookieSheet = true
              } else {
                showsQrLoginSheet = true
              }
            } label: {
              Label(
                "115: \(store.pan115UidSummary)",
                systemImage: store.pan115Status == .online
                  ? "checkmark.shield.fill" : "qrcode.viewfinder"
              )
              .font(.caption.weight(.semibold))
            }
            .buttonStyle(.bordered)
          }
        }
      }
    }
  }

  // MARK: - 筛选与排序

  private var seasonFilterBar: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        Button {
          filter.season = nil
          Task { await loadSharesOnly() }
        } label: {
          OmniHubPill("全部分季", isSelected: filter.season == nil)
        }
        .buttonStyle(.plain)

        ForEach(availableSeasons, id: \.season) { item in
          Button {
            filter.season = item.season
            Task { await loadSharesOnly() }
          } label: {
            OmniHubPill(
              "第 \(item.season) 季 (\(item.shareCount))",
              isSelected: filter.season == item.season
            )
          }
          .buttonStyle(.plain)
        }
      }
    }
  }

  private var filterControlsBar: some View {
    ScrollView(.horizontal, showsIndicators: false) {
      HStack(spacing: 8) {
        ForEach(Dian115ResolutionFilter.allCases, id: \.rawValue) { res in
          let title = res == .all ? "全部画质" : res.rawValue
          Button {
            filter.resolution = res
          } label: {
            OmniHubPill(title, isSelected: filter.resolution == res)
          }
          .buttonStyle(.plain)
        }

        Divider().frame(height: 18)

        ForEach(Dian115ChannelFilter.allCases, id: \.rawValue) { ch in
          let title: String =
            switch ch {
            case .all: "全部渠道"
            case .pan115: "115"
            case .offline: "离线/磁力"
            }
          Button {
            filter.channel = ch
          } label: {
            OmniHubPill(title, isSelected: filter.channel == ch)
          }
          .buttonStyle(.plain)
        }

        Button {
          filter.chineseSubtitleOnly.toggle()
        } label: {
          OmniHubPill("仅中字", symbol: "captions.bubble", isSelected: filter.chineseSubtitleOnly)
        }
        .buttonStyle(.plain)
      }
    }
  }

  private var sortMenu: some View {
    Menu {
      Section("排序方式") {
        ForEach(Dian115ShareSortOrder.allCases, id: \.rawValue) { order in
          Button {
            filter.sortOrder = order
          } label: {
            if filter.sortOrder == order {
              Label(sortTitle(order), systemImage: "checkmark")
            } else {
              Text(sortTitle(order))
            }
          }
        }
      }
    } label: {
      Image(systemName: "arrow.up.arrow.down.circle")
    }
    .tint(.primary)
    .accessibilityLabel("排序方式")
  }

  private func sortTitle(_ order: Dian115ShareSortOrder) -> String {
    switch order {
    case .sizeDesc: return "体积降序（默认）"
    case .useDesc: return "热度降序"
    case .dateDesc: return "时间降序"
    }
  }

  // MARK: - 状态占位卡片

  private var loadingCard: some View {
    OmniHubPanel(padding: 20) {
      HStack(spacing: 12) {
        ProgressView()
        Text("正在检索癫影 115 资源列表…")
          .font(.subheadline)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func errorCard(_ message: String) -> some View {
    OmniHubPanel(padding: 18) {
      VStack(alignment: .leading, spacing: 10) {
        Label("加载癫影资源失败", systemImage: "exclamationmark.triangle.fill")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(OmniHubTheme.warning)
        Text(message)
          .font(.footnote)
          .foregroundStyle(.secondary)
        HStack(spacing: 10) {
          Button("重试") {
            Task { await loadAll(refreshStatus: true) }
          }
          .buttonStyle(.borderedProminent)
          Button("授权续期") {
            showsAuthWebSheet = true
          }
          .buttonStyle(.bordered)
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private var emptyCard: some View {
    OmniHubPanel(padding: 18) {
      VStack(alignment: .leading, spacing: 8) {
        Label("暂无匹配的癫影资源", systemImage: "tray")
          .font(.subheadline.weight(.semibold))
        Text(shares.isEmpty ? "当前影视在癫影库暂无候选分享，可尝试切换 PanSou 搜索。" : "当前筛选条件下无匹配条目，可放宽分辨率或渠道过滤。")
          .font(.footnote)
          .foregroundStyle(.secondary)
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  // MARK: - 业务加载与动作

  private func loadAll(refreshStatus: Bool) async {
    if refreshStatus {
      await store.refreshDian115Status()
    }
    await loadSharesOnly()
  }

  private func loadSharesOnly() async {
    isLoading = true
    errorMessage = nil
    defer { isLoading = false }

    do {
      let result = try await store.dian115Client.mediaSharesWithFallback(
        title: context.preferredKeyword,
        tmdbId: resolvedTmdbId ?? context.tmdbId,
        mediaType: context.mediaType,
        season: filter.season
      )
      if result.tmdbId > 0 {
        resolvedTmdbId = result.tmdbId
      }
      availableSeasons = result.response.availableSeasons
      shares = result.response.shares
    } catch {
      errorMessage = store.humanReadableError(error)
    }
  }

  /// 发起用户触发的癫影分享解锁，并在解锁成功后自动尝试转存到 115。
  private func unlockShare(_ share: Dian115ShareItem, turnstileToken: String?) async {
    unlockingShareId = share.id
    defer { unlockingShareId = nil }

    let activeTmdbId = resolvedTmdbId ?? context.tmdbId
    let activeSeason = filter.season ?? share.season ?? context.season

    do {
      let unlockResult = try await store.unlockDian115Share(
        shareId: share.id,
        resourceId: share.resourceId,
        turnstileToken: turnstileToken,
        tmdbId: activeTmdbId,
        mediaType: context.mediaType,
        season: activeSeason
      )
      feedbackBanner = (.success, "解锁成功，凭据已缓存 24 小时")
      await loadSharesOnly()
      let refreshedItem = shares.first(where: { $0.id == share.id }) ?? share
      await autoTransferUnlockedShare(item: refreshedItem, unlock: unlockResult)
    } catch Dian115Error.turnstileRequired {
      turnstileTarget = TurnstilePendingTarget(
        id: share.id,
        share: share,
        tmdbId: activeTmdbId,
        mediaType: context.mediaType,
        season: activeSeason ?? 0
      )
    } catch {
      feedbackBanner = (.error, store.humanReadableError(error))
    }
  }

  /// 处理 Turnstile 兜底解锁成功回调：先刷新缓存与列表，再解析最新解锁结果并尝试自动转存。
  private func handleTurnstileFallbackUnlockSucceeded(for share: Dian115ShareItem) async {
    await store.notifyUnlockCacheUpdated()
    await loadSharesOnly()
    let refreshedItem = shares.first(where: { $0.id == share.id }) ?? share
    guard
      let resolvedUnlock = store.cachedUnlockResult(for: share.id)
        ?? refreshedItem.asUnlockResult()
    else {
      feedbackBanner = (.warning, "解锁成功，但未返回可转存链接")
      return
    }
    await autoTransferUnlockedShare(item: refreshedItem, unlock: resolvedUnlock)
  }

  /// 解锁成功后按规范化计划自动调用 115 转存路径，并保留解锁状态与反馈提示。
  private func autoTransferUnlockedShare(
    item: Dian115ShareItem,
    unlock: Dian115UnlockResult
  ) async {
    guard !autoTransferringShareIds.contains(item.id),
      !autoTransferredShareIds.contains(item.id)
    else {
      return
    }
    autoTransferringShareIds.insert(item.id)
    defer { autoTransferringShareIds.remove(item.id) }

    let plan = Dian115AutoTransferPlan.make(
      item: item,
      unlock: unlock,
      fallbackTitle: context.preferredKeyword,
      mediaType: context.mediaType
    )

    guard plan.isTransferable else {
      feedbackBanner = (.warning, "解锁成功，但未返回可转存链接")
      return
    }

    guard store.pan115HasCookie else {
      feedbackBanner = (.warning, "解锁成功，但 115 尚未登录；请先登录 115 或稍后手动点击“转存到 115”")
      return
    }

    do {
      let result = try await store.performPan115Transfer(
        mediaType: plan.mediaType,
        shareItem: plan.shareItem,
        shareUrl: plan.shareUrl,
        receiveCode: plan.receiveCode,
        magnetUrl: plan.magnetUrl,
        magnetUrls: plan.magnetUrls
      )
      let detail = result.message.trimmingCharacters(in: .whitespacesAndNewlines)
      if result.success {
        autoTransferredShareIds.insert(item.id)
        let message = detail.isEmpty ? "解锁成功，已自动转存到 115" : "解锁成功，\(detail)"
        feedbackBanner = (.success, message)
      } else {
        let reason = detail.isEmpty ? "115 转存未成功" : detail
        feedbackBanner = (.error, "解锁成功，但自动转存失败：\(reason)")
      }
    } catch {
      feedbackBanner = (.error, "解锁成功，但自动转存失败：\(store.humanReadableError(error))")
    }
  }

  private func presentTransferConfirm(for item: Dian115ShareItem, unlock: Dian115UnlockResult) {
    let shareUrl = unlock.shareUrl.trimmingCharacters(in: .whitespacesAndNewlines)
    let offlineCandidates =
      !unlock.urls.isEmpty
      ? unlock.urls
      : (unlock.magnetUrl.isEmpty ? item.resolvedOfflineUrls : [unlock.magnetUrl])

    transferDraft = Pan115TransferDraft(
      title: item.fileName ?? context.preferredKeyword,
      mediaType: context.mediaType,
      shareItem: item,
      shareUrl: shareUrl.isEmpty ? nil : shareUrl,
      receiveCode: unlock.receiveCode.isEmpty ? nil : unlock.receiveCode,
      magnetUrl: offlineCandidates.first,
      magnetUrls: offlineCandidates
    )
  }
}
