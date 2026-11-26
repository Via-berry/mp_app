import SwiftUI

/// 纯 Swift 媒体上下文，供 M3 上游最小钩子层传入 OmniHub 渠道选择器与搜索页；不依赖任何 `MoviePilotAPI` 或 `MoviePilotSession` 类型。
struct OmniHubMediaContext: Sendable, Hashable, Equatable {
  let title: String
  let originalTitle: String?
  let tmdbId: Int?
  let mediaType: String
  let year: String?
  let posterUrl: String?
  let season: Int?

  init(
    title: String,
    originalTitle: String? = nil,
    tmdbId: Int? = nil,
    mediaType: String = "movie",
    year: String? = nil,
    posterUrl: String? = nil,
    season: Int? = nil
  ) {
    self.title = title.trimmingCharacters(in: .whitespacesAndNewlines)
    let cleanedOriginal = originalTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.originalTitle = (cleanedOriginal?.isEmpty == false) ? cleanedOriginal : nil
    self.tmdbId = (tmdbId ?? 0) > 0 ? tmdbId : nil
    self.mediaType = Self.normalizeMediaType(mediaType)
    let cleanedYear = year?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.year = (cleanedYear?.isEmpty == false) ? cleanedYear : nil
    let cleanedPoster = posterUrl?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.posterUrl = (cleanedPoster?.isEmpty == false) ? cleanedPoster : nil
    if let season, season > 0 {
      self.season = season
    } else {
      self.season = nil
    }
  }

  /// 供各网盘/影视检索使用的首选关键词。
  var preferredKeyword: String {
    if !title.isEmpty {
      return title
    }
    return originalTitle ?? ""
  }

  /// 是否为剧集类型。
  var isTelevision: Bool {
    mediaType == "tv"
  }

  /// 将任意上游媒体类型字符串归一化为 `"movie"` 或 `"tv"`。
  static func normalizeMediaType(_ raw: String?) -> String {
    let lower = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
    if lower.contains("tv")
      || lower.contains("剧")
      || lower.contains("show")
      || lower.contains("series")
      || lower.contains("anime")
    {
      return "tv"
    }
    return "movie"
  }
}

/// 三渠道搜索入口标识。
enum OmniHubSearchChannel: String, CaseIterable, Identifiable, Sendable, Hashable {
  case pt
  case dian115
  case pansou

  var id: String { rawValue }

  var title: String {
    switch self {
    case .pt: return "PT 站点"
    case .dian115: return "癫影 115"
    case .pansou: return "PanSou 网盘搜"
    }
  }

  var subtitle: String {
    switch self {
    case .pt: return "MoviePilot 站内资源聚合检索"
    case .dian115: return "TMDB 精准匹配 · 115 分享与离线解锁"
    case .pansou: return "多网盘聚合搜索 · 115 快照实时测容"
    }
  }

  var symbol: String {
    switch self {
    case .pt: return "server.rack"
    case .dian115: return "film.stack"
    case .pansou: return "cloud.fill"
    }
  }
}

/// OmniHub 独立原生路由目标（供详情页 Push 全屏页、更多页与设置页复用）。
enum OmniHubDestination: Hashable, Sendable {
  case dian115(OmniHubMediaContext)
  case pansou(OmniHubMediaContext)
  case cloudSearch(initialKeyword: String?)
  case settings
}

/// OmniHub 对上游暴露的唯一入口桥接门面（M3 仅通过本文件与 `OmniHubMediaContext` 接入）。
@MainActor
enum OmniHubEntryBridge {
  /// 构造三渠道选择 Sheet；无 PT `search` 权限时仍允许用户选择「癫影 115」与「PanSou」。
  static func searchSelectorSheet(
    context: OmniHubMediaContext,
    allowPTSearch: Bool,
    store: OmniHubStore = .shared,
    onSelectChannel: @escaping @MainActor (OmniHubSearchChannel) -> Void
  ) -> some View {
    SearchSourceSelectorSheet(
      context: context,
      allowPTSearch: allowPTSearch,
      store: store,
      onSelectChannel: onSelectChannel
    )
    .omniGlassSheet()
    .omniAdaptiveSheetSizing()
  }

  /// 根据 `OmniHubDestination` 返回全屏推入的目标视图。
  @ViewBuilder
  static func destinationView(
    for destination: OmniHubDestination,
    store: OmniHubStore = .shared
  ) -> some View {
    switch destination {
    case .dian115(let context):
      Dian115ShareView(context: context, store: store)
    case .pansou(let context):
      PansouShareView(context: context, store: store)
    case .cloudSearch(let initialKeyword):
      OmniCloudResourceSearchPage(initialKeyword: initialKeyword, store: store)
    case .settings:
      OmniHubSettingsPage(store: store)
    }
  }

  /// 直接构造癫影 115 全屏分享列表页。
  static func dian115View(
    context: OmniHubMediaContext,
    store: OmniHubStore = .shared
  ) -> some View {
    Dian115ShareView(context: context, store: store)
  }

  /// 直接构造 PanSou 全屏搜索页。
  static func pansouView(
    context: OmniHubMediaContext,
    store: OmniHubStore = .shared
  ) -> some View {
    PansouShareView(context: context, store: store)
  }

  /// 构造独立「网盘资源搜索页」（挂载于「更多 → 资源与媒体流转」）。
  static func cloudResourceSearchPage(
    initialKeyword: String? = nil,
    store: OmniHubStore = .shared
  ) -> some View {
    OmniCloudResourceSearchPage(initialKeyword: initialKeyword, store: store)
  }

  /// 构造 OmniHub 独立设置页。
  static func settingsPage(store: OmniHubStore = .shared) -> some View {
    OmniHubSettingsPage(store: store)
  }
}
