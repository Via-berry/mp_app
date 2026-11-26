import OmniHubKit
import SwiftUI

/// PanSou 搜索结果卡片：展示清洗标题、渠道、正则提取规格、115 快照测容信息、提取码与安全转存入口。
@MainActor
struct PansouShareCard: View {
  let item: PansouItem
  let snapInfo: Pan115ShareSnapInfo?
  let isProbingSnap: Bool
  let onProbeSnap: (() -> Void)?
  let onTransfer: () -> Void
  let onCopyFeedback: (String) -> Void

  private var channelMeta: (label: String, tint: Color) {
    switch item.type {
    case .pan115: return ("115 网盘", OmniHubTheme.info)
    case .quark: return ("夸克网盘", OmniHubTheme.cyan)
    case .aliyun: return ("阿里云盘", OmniHubTheme.brand)
    case .baidu: return ("百度网盘", OmniHubTheme.info)
    case .xunlei: return ("迅雷云盘", OmniHubTheme.brand)
    case .uc: return ("UC 网盘", OmniHubTheme.warning)
    case .tianyi: return ("天翼云盘", OmniHubTheme.pink)
    case .pan123: return ("123 云盘", OmniHubTheme.success)
    case .magnet: return ("磁力链接", OmniHubTheme.warning)
    case .ed2k: return ("电驴 ed2k", OmniHubTheme.pink)
    default: return (item.type.rawValue.uppercased(), OmniHubTheme.accentColor)
    }
  }

  private var displayTitle: String {
    if !item.metadata.cleanTitle.isEmpty {
      return item.metadata.cleanTitle
    }
    let trimmedNote = item.note.trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmedNote.isEmpty {
      return trimmedNote
    }
    return item.url
  }

  private var supports115Transfer: Bool {
    item.type == .pan115 || item.type == .magnet || item.type == .ed2k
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

        metadataTagsRow

        if item.type == .pan115 {
          snapStatusRow
        }

        if !item.note.isEmpty && item.note != displayTitle {
          Text(item.note)
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(2)
        }

        HStack(spacing: 8) {
          if !item.source.isEmpty {
            Label(item.source, systemImage: "antenna.radiowaves.left.and.right")
              .font(.caption2)
              .foregroundStyle(.secondary)
              .lineLimit(1)
          }
          Spacer(minLength: 4)
          if !item.datetime.isEmpty {
            Text(String(item.datetime.prefix(16)))
              .font(.caption2)
              .foregroundStyle(.tertiary)
          }
        }

        actionRow
      }
    }
  }

  private var headerRow: some View {
    HStack(spacing: 6) {
      OmniHubBadge(channelMeta.label, tint: channelMeta.tint, filled: true)

      if let season = item.metadata.season {
        OmniHubBadge("S\(String(format: "%02d", season))", tint: OmniHubTheme.cyan)
      }

      if let size = item.metadata.sizeText {
        OmniHubBadge(size)
      }

      Spacer(minLength: 4)

      if !item.password.isEmpty {
        OmniHubBadge("码: \(item.password)", tint: OmniHubTheme.warning)
      }
    }
  }

  private var metadataTagsRow: some View {
    let tags = collectMetadataTags()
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

  @ViewBuilder
  private var snapStatusRow: some View {
    if let snapInfo {
      HStack(spacing: 6) {
        Image(systemName: snapInfo.isValid ? "checkmark.seal.fill" : "xmark.seal.fill")
          .font(.caption2)
          .foregroundStyle(snapInfo.isValid ? OmniHubTheme.success : OmniHubTheme.danger)
        if snapInfo.isValid {
          let titleText = (snapInfo.title?.isEmpty == false) ? "\(snapInfo.title!) · " : ""
          Text("\(titleText)\(snapInfo.formattedSize) · \(snapInfo.fileCount) 个文件")
            .font(.caption2)
            .foregroundStyle(OmniHubTheme.success)
            .lineLimit(1)
        } else {
          Text(snapInfo.errorMessage ?? "分享已失效")
            .font(.caption2)
            .foregroundStyle(OmniHubTheme.danger)
            .lineLimit(1)
        }
      }
      .padding(.horizontal, 8)
      .padding(.vertical, 5)
      .frame(maxWidth: .infinity, alignment: .leading)
      .background {
        RoundedRectangle(cornerRadius: 8, style: .continuous)
          .fill(
            (snapInfo.isValid ? OmniHubTheme.success : OmniHubTheme.danger).opacity(0.08)
          )
      }
    } else if isProbingSnap {
      HStack(spacing: 6) {
        ProgressView().controlSize(.mini)
        Text("正在检测 115 分享有效性…")
          .font(.caption2)
          .foregroundStyle(.secondary)
      }
    }
  }

  private var actionRow: some View {
    HStack(spacing: 8) {
      if supports115Transfer {
        let isInvalid115 = (item.type == .pan115 && snapInfo?.isValid == false)
        Button(action: onTransfer) {
          Label(
            item.type == .pan115 ? "转存到 115" : "115 离线下载",
            systemImage: item.type == .pan115
              ? "square.and.arrow.down.on.square" : "bolt.horizontal.circle"
          )
          .font(.caption.weight(.semibold))
          .frame(maxWidth: .infinity)
          .padding(.vertical, 8)
        }
        .buttonStyle(.borderedProminent)
        .tint(OmniHubTheme.accentColor)
        .disabled(isInvalid115)
      }

      Button {
        let content =
          item.password.isEmpty ? item.url : "\(item.url) 提取码: \(item.password)"
        OmniHubClipboard.copy(content)
        onCopyFeedback("已复制资源链接")
      } label: {
        Label("复制链接", systemImage: "doc.on.doc")
          .font(.caption.weight(.semibold))
          .frame(maxWidth: supports115Transfer ? nil : .infinity)
          .padding(.horizontal, 10)
          .padding(.vertical, 8)
      }
      .buttonStyle(.bordered)

      if !item.password.isEmpty {
        Button {
          OmniHubClipboard.copy(item.password)
          onCopyFeedback("已复制提取码：\(item.password)")
        } label: {
          Text("复制码")
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 8)
            .padding(.vertical, 8)
        }
        .buttonStyle(.bordered)
      }

      if item.type == .pan115, snapInfo == nil, let onProbeSnap {
        Button(action: onProbeSnap) {
          Image(systemName: "checkmark.shield")
            .font(.caption.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 8)
        }
        .buttonStyle(.bordered)
        .accessibilityLabel("检测 115 快照容量")
      }
    }
  }

  private struct TagItem {
    let title: String
    let tint: Color?
  }

  private func collectMetadataTags() -> [TagItem] {
    var tags: [TagItem] = []
    if let res = item.metadata.resolution {
      tags.append(TagItem(title: res, tint: res == "4K" ? OmniHubTheme.warning : OmniHubTheme.info))
    }
    if item.metadata.hasChineseSubtitle {
      tags.append(TagItem(title: "中字", tint: OmniHubTheme.success))
    }
    if let hdr = item.metadata.hdr {
      tags.append(TagItem(title: hdr, tint: OmniHubTheme.pink))
    }
    if let vCodec = item.metadata.videoCodec {
      tags.append(TagItem(title: vCodec, tint: nil))
    }
    if let aCodec = item.metadata.audioCodec {
      tags.append(TagItem(title: aCodec, tint: nil))
    }
    return tags
  }
}
