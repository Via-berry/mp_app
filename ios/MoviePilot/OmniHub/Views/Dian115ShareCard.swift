import OmniHubKit
import SwiftUI

/// 癫影 115 分享资源卡片：展示规格标签、积分/解锁状态、凭据复制与一键转存入口。
@MainActor
struct Dian115ShareCard: View {
  let item: Dian115ShareItem
  let cachedUnlock: Dian115UnlockResult?
  let isUnlocking: Bool
  let onUnlock: () -> Void
  let onTransfer: (Dian115UnlockResult) -> Void
  let onCopyFeedback: (String) -> Void

  private var effectiveUnlock: Dian115UnlockResult? {
    if let cachedUnlock, cachedUnlock.hasValidLink {
      return cachedUnlock
    }
    if item.isUnlocked, let projected = item.asUnlockResult() {
      return projected
    }
    return nil
  }

  private var isEffectivelyUnlocked: Bool {
    effectiveUnlock != nil
  }

  private var displayTitle: String {
    if let fileName = item.fileName?.trimmingCharacters(in: .whitespacesAndNewlines),
      !fileName.isEmpty
    {
      return fileName
    }
    if let tagRaw = item.tagRaw?.trimmingCharacters(in: .whitespacesAndNewlines), !tagRaw.isEmpty {
      return tagRaw
    }
    return item.is115 ? "115 网盘分享 #\(item.id)" : "离线磁力资源 #\(item.id)"
  }

  var body: some View {
    OmniHubPanel(padding: 14) {
      VStack(alignment: .leading, spacing: 10) {
        headerRow
        Text(displayTitle)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
          .lineLimit(3)
          .frame(maxWidth: .infinity, alignment: .leading)

        specTagsRow

        if !item.fileList.isEmpty {
          filePreviewBox
        }

        metaFooterRow

        if let unlock = effectiveUnlock {
          unlockedDetailBox(unlock)
        }

        actionRow
      }
    }
  }

  private var headerRow: some View {
    HStack(spacing: 6) {
      OmniHubBadge(
        item.is115 ? "115 分享" : "离线磁力",
        tint: item.is115 ? OmniHubTheme.info : OmniHubTheme.brand,
        filled: true
      )

      if let season = item.season, season > 0 {
        OmniHubBadge("S\(String(format: "%02d", season))", tint: OmniHubTheme.cyan)
      } else if let seasons = item.seasons, !seasons.isEmpty, seasons != "0" {
        OmniHubBadge("第 \(seasons) 季", tint: OmniHubTheme.cyan)
      }

      if let size = item.totalSizeHuman, !size.isEmpty {
        OmniHubBadge(size)
      }

      Spacer(minLength: 4)

      if isEffectivelyUnlocked {
        OmniHubBadge("已解锁", tint: OmniHubTheme.success)
      } else if item.unlockCost > 0 {
        OmniHubBadge("\(item.unlockCost) 积分", tint: OmniHubTheme.warning)
      } else {
        OmniHubBadge("免费解锁", tint: OmniHubTheme.success)
      }
    }
  }

  private var specTagsRow: some View {
    let tags = collectTags()
    return Group {
      if !tags.isEmpty {
        ScrollView(.horizontal, showsIndicators: false) {
          HStack(spacing: 6) {
            ForEach(tags, id: \.title) { tag in
              OmniHubBadge(tag.title, tint: tag.tint)
            }
          }
        }
      }
    }
  }

  private var filePreviewBox: some View {
    VStack(alignment: .leading, spacing: 3) {
      ForEach(Array(item.fileList.prefix(3).enumerated()), id: \.offset) { _, file in
        Text("• \(file)")
          .font(.caption2)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      }
      if item.fileList.count > 3 {
        Text("等共 \(item.fileList.count) 个文件")
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }
    }
    .padding(8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(OmniHubTheme.fieldFill)
    }
  }

  private var metaFooterRow: some View {
    HStack(spacing: 10) {
      if let sharer = item.sharerName, !sharer.isEmpty {
        HStack(spacing: 4) {
          Image(systemName: item.isVipSharer ? "crown.fill" : "person.fill")
            .font(.caption2)
            .foregroundStyle(item.isVipSharer ? OmniHubTheme.warning : .secondary)
          Text(sharer)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
      }
      if item.useCount > 0 {
        Label("\(item.useCount)", systemImage: "flame")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      if let episodes = item.episodes, !episodes.isEmpty {
        Text("集数: \(episodes)")
          .font(.caption)
          .foregroundStyle(.secondary)
          .lineLimit(1)
      } else if let epCount = item.episodeCount, epCount > 0 {
        Text("\(epCount) 集")
          .font(.caption)
          .foregroundStyle(.secondary)
      }
      Spacer(minLength: 4)
      if let createdAt = item.createdAt, !createdAt.isEmpty {
        Text(String(createdAt.prefix(10)))
          .font(.caption2)
          .foregroundStyle(.tertiary)
      }
    }
  }

  private func unlockedDetailBox(_ unlock: Dian115UnlockResult) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      if !unlock.shareUrl.isEmpty {
        HStack(spacing: 6) {
          Image(systemName: "link")
            .font(.caption2)
            .foregroundStyle(OmniHubTheme.info)
          Text(unlock.shareUrl)
            .font(.caption2.monospaced())
            .foregroundStyle(.secondary)
            .lineLimit(1)
          Spacer(minLength: 4)
          if !unlock.receiveCode.isEmpty {
            OmniHubBadge("码: \(unlock.receiveCode)", tint: OmniHubTheme.info)
          }
        }
      } else if !unlock.urls.isEmpty || !unlock.magnetUrl.isEmpty {
        let count = max(unlock.urls.count, unlock.magnetUrl.isEmpty ? 0 : 1)
        HStack(spacing: 6) {
          Image(systemName: "bolt.horizontal.circle.fill")
            .font(.caption2)
            .foregroundStyle(OmniHubTheme.brand)
          Text("已获取 \(count) 条离线链接")
            .font(.caption)
            .foregroundStyle(.secondary)
        }
      }
    }
    .padding(8)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(OmniHubTheme.success.opacity(0.08))
        .overlay {
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(OmniHubTheme.success.opacity(0.22), lineWidth: 0.6)
        }
    }
  }

  /// 卡片底部操作区：未解锁时右对齐解锁按钮；已解锁时优先单行展示轻量化复制与右对齐转存入口，窄屏或大字号下自动回退为双行布局。
  private var actionRow: some View {
    Group {
      if let unlock = effectiveUnlock {
        unlockedActionRow(unlock)
      } else {
        lockedActionRow
      }
    }
  }

  /// 未解锁状态操作区：前置弹性占位将紧凑解锁按钮右对齐，并保留加载与禁用态。
  private var lockedActionRow: some View {
    HStack {
      Spacer(minLength: 0)
      Button(action: onUnlock) {
        HStack(spacing: 6) {
          if isUnlocking {
            ProgressView()
              .controlSize(.small)
          } else {
            Image(systemName: "lock.open.fill")
          }
          Text(isUnlocking ? "正在解锁…" : "解锁资源")
            .font(.caption.weight(.semibold))
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
        }
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
      }
      .buttonStyle(.borderedProminent)
      .controlSize(.small)
      .tint(OmniHubTheme.accentColor)
      .disabled(isUnlocking)
    }
  }

  /// 已解锁状态操作区：常规宽度下单行左放复制、右放紧凑主转存按钮；空间不足时复制操作换行，主按钮始终保持右对齐且文案不换行。
  @ViewBuilder
  private func unlockedActionRow(_ unlock: Dian115UnlockResult) -> some View {
    ViewThatFits(in: .horizontal) {
      HStack(spacing: 10) {
        copyLinkButton(unlock)
        if !unlock.receiveCode.isEmpty {
          copyReceiveCodeButton(unlock.receiveCode)
        }
        Spacer(minLength: 8)
        transferButton(unlock)
      }

      VStack(alignment: .trailing, spacing: 8) {
        ViewThatFits(in: .horizontal) {
          HStack(spacing: 10) {
            copyLinkButton(unlock)
            if !unlock.receiveCode.isEmpty {
              copyReceiveCodeButton(unlock.receiveCode)
            }
            Spacer(minLength: 0)
          }

          VStack(alignment: .leading, spacing: 4) {
            copyLinkButton(unlock)
            if !unlock.receiveCode.isEmpty {
              copyReceiveCodeButton(unlock.receiveCode)
            }
          }
          .frame(maxWidth: .infinity, alignment: .leading)
        }

        HStack {
          Spacer(minLength: 0)
          transferButton(unlock)
        }
      }
    }
  }

  /// 紧凑型主转存按钮：保持固有宽度与高亮强调样式，不拉满整行。
  private func transferButton(_ unlock: Dian115UnlockResult) -> some View {
    Button {
      onTransfer(unlock)
    } label: {
      Label("转存到 115", systemImage: "square.and.arrow.down.on.square")
        .font(.caption.weight(.semibold))
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
    }
    .buttonStyle(.borderedProminent)
    .controlSize(.small)
    .tint(OmniHubTheme.accentColor)
  }

  /// 轻量化复制主链接按钮：采用无边框文本样式降低视觉权重，同时保留足够点击热区与无障碍标签。
  private func copyLinkButton(_ unlock: Dian115UnlockResult) -> some View {
    Button {
      copyPrimaryLink(from: unlock)
    } label: {
      Label("复制链接", systemImage: "doc.on.doc")
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("复制链接")
  }

  /// 轻量化复制提取码按钮：采用无边框文本样式降低视觉权重，同时保留足够点击热区与无障碍标签。
  private func copyReceiveCodeButton(_ receiveCode: String) -> some View {
    Button {
      OmniHubClipboard.copy(receiveCode)
      onCopyFeedback("已复制提取码：\(receiveCode)")
    } label: {
      Text("复制提取码")
        .font(.caption.weight(.medium))
        .foregroundStyle(.secondary)
        .lineLimit(1)
        .fixedSize(horizontal: true, vertical: false)
        .padding(.horizontal, 4)
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }
    .buttonStyle(.plain)
    .accessibilityLabel("复制提取码")
  }

  private func copyPrimaryLink(from unlock: Dian115UnlockResult) {
    let textToCopy: String
    if !unlock.shareUrl.isEmpty {
      if unlock.receiveCode.isEmpty {
        textToCopy = unlock.shareUrl
      } else {
        textToCopy = "\(unlock.shareUrl) 提取码: \(unlock.receiveCode)"
      }
    } else if !unlock.urls.isEmpty {
      textToCopy = unlock.urls.joined(separator: "\n")
    } else {
      textToCopy = unlock.magnetUrl
    }
    OmniHubClipboard.copy(textToCopy)
    onCopyFeedback("已复制到剪贴板")
  }

  private struct TagItem {
    let title: String
    let tint: Color?
  }

  private func collectTags() -> [TagItem] {
    var result: [TagItem] = []
    if let res = item.resolution, !res.isEmpty {
      let is4K = res.lowercased().contains("4k") || res.contains("2160")
      result.append(TagItem(title: res, tint: is4K ? OmniHubTheme.warning : OmniHubTheme.info))
    }
    if item.hasChineseSubtitle {
      result.append(TagItem(title: "中字", tint: OmniHubTheme.success))
    }
    if let hdr = item.hdr, !hdr.isEmpty {
      result.append(TagItem(title: hdr, tint: OmniHubTheme.pink))
    }
    if let vCodec = item.videoCodec, !vCodec.isEmpty {
      result.append(TagItem(title: vCodec, tint: nil))
    }
    if let aCodec = item.audioCodec, !aCodec.isEmpty {
      result.append(TagItem(title: aCodec, tint: nil))
    }
    if let source = item.source, !source.isEmpty {
      result.append(TagItem(title: source, tint: nil))
    }
    return result
  }
}

/// 跨 UIKit 安全剪贴板写入辅助。
@MainActor
enum OmniHubClipboard {
  static func copy(_ text: String) {
    UIPasteboard.general.string = text
  }
}
