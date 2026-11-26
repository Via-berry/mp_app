import OmniHubKit
import SwiftUI

/// 三渠道搜索选择弹层：展示「PT 站点 / 癫影 115 / PanSou」；即使当前账号无 PT `search` 权限，仍允许使用网盘搜索。
@MainActor
struct SearchSourceSelectorSheet: View {
  let context: OmniHubMediaContext
  let allowPTSearch: Bool
  @ObservedObject var store: OmniHubStore
  let onSelectChannel: @MainActor (OmniHubSearchChannel) -> Void

  @Environment(\.dismiss) private var dismiss

  var body: some View {
    NavigationStack {
      ZStack {
        OmniHubBackground()
        ScrollView {
          VStack(alignment: .leading, spacing: 14) {
            mediaSummaryHeader

            if !allowPTSearch {
              OmniHubFeedbackBanner(
                tone: .info,
                message: "当前 MoviePilot 账号暂无 PT 站点搜索权限，仍可正常使用癫影 115 与 PanSou 网盘搜索。"
              )
            }

            VStack(spacing: 10) {
              ForEach(OmniHubSearchChannel.allCases) { channel in
                channelRow(channel)
              }
            }
          }
          .padding(OmniHubTheme.defaultMargin)
        }
        .scrollIndicators(.hidden)
      }
      .navigationTitle("选择搜索渠道")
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
    .presentationDetents([.medium, .large])
    .presentationDragIndicator(.visible)
  }

  private var mediaSummaryHeader: some View {
    OmniHubPanel(padding: 14) {
      VStack(alignment: .leading, spacing: 6) {
        Text(context.preferredKeyword.isEmpty ? "资源检索" : context.preferredKeyword)
          .font(.headline)
          .foregroundStyle(.primary)
        HStack(spacing: 6) {
          OmniHubBadge(context.isTelevision ? "剧集" : "电影", tint: OmniHubTheme.info)
          if let year = context.year {
            OmniHubBadge(year)
          }
          if let tmdbId = context.tmdbId {
            OmniHubBadge("TMDB \(tmdbId)", tint: OmniHubTheme.cyan)
          }
          if let season = context.season {
            OmniHubBadge("第 \(season) 季", tint: OmniHubTheme.brand)
          }
        }
      }
      .frame(maxWidth: .infinity, alignment: .leading)
    }
  }

  private func channelRow(_ channel: OmniHubSearchChannel) -> some View {
    let isDisabled = (channel == .pt && !allowPTSearch)
    let tint: Color =
      switch channel {
      case .pt: OmniHubTheme.info
      case .dian115: OmniHubTheme.brand
      case .pansou: OmniHubTheme.cyan
      }

    return Button {
      guard !isDisabled else { return }
      dismiss()
      onSelectChannel(channel)
    } label: {
      OmniHubPanel(padding: 14) {
        HStack(spacing: 12) {
          ZStack {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .fill(tint.opacity(isDisabled ? 0.08 : 0.18))
            Image(systemName: channel.symbol)
              .font(.system(size: 18, weight: .semibold))
              .foregroundStyle(isDisabled ? .secondary : tint)
          }
          .frame(width: 40, height: 40)

          VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
              Text(channel.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(isDisabled ? .secondary : .primary)
              if isDisabled {
                OmniHubBadge("无权限", tint: OmniHubTheme.warning)
              } else if channel == .dian115, store.dian115Status.isAuthenticated {
                OmniHubBadge("积分 \(store.dian115Status.points)", tint: OmniHubTheme.success)
              } else if channel == .pansou {
                OmniHubBadge("含 115 测容", tint: OmniHubTheme.cyan)
              }
            }
            Text(isDisabled ? "当前账号缺少站内搜索权限" : channel.subtitle)
              .font(.caption)
              .foregroundStyle(.secondary)
              .lineLimit(2)
          }

          Spacer(minLength: 4)

          Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary.opacity(isDisabled ? 0.3 : 0.65))
        }
      }
      .opacity(isDisabled ? 0.65 : 1)
    }
    .buttonStyle(.plain)
    .disabled(isDisabled)
  }
}
