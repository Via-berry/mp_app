import OmniHubKit
import SwiftUI

/// OmniHub 智能助手原生富交互动作卡片：按 `action_id` 拉取安全动作详情并展示来源、媒体、规格、积分费用、目标目录与风险/过期提示，底部透传通用选择按钮且不消费或执行动作。
@MainActor
struct OmniHubAgentActionCard<ChoiceButtons: View>: View {
  let actionID: String
  private let provider: any OmniHubAgentActionProviding
  private let fallbackTitle: String?
  private let fallbackPrompt: String
  private let choiceButtons: ChoiceButtons

  @State private var loadState: OmniHubAgentActionLoadState = .loading
  @State private var reloadNonce: Int = 0

  /// 初始化 OmniHub 智能助手动作卡片。
  init(
    actionID: String,
    client: any OmniHubAgentActionProviding,
    fallbackTitle: String? = nil,
    fallbackPrompt: String = "",
    @ViewBuilder choiceButtons: () -> ChoiceButtons
  ) {
    self.actionID = actionID
    self.provider = client
    let trimmedTitle = fallbackTitle?.trimmingCharacters(in: .whitespacesAndNewlines)
    self.fallbackTitle = (trimmedTitle?.isEmpty == false) ? trimmedTitle : nil
    self.fallbackPrompt = fallbackPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
    self.choiceButtons = choiceButtons()
  }

  var body: some View {
    TimelineView(.periodic(from: .now, by: 10)) { timeline in
      let nowUnix = Int64(timeline.date.timeIntervalSince1970)
      let currentState = loadState.resolved(nowUnixSeconds: nowUnix)

      OmniHubPanel(padding: 14, showsShadow: false) {
        VStack(alignment: .leading, spacing: 12) {
          switch currentState {
          case .loading:
            loadingSection
          case .ready(let action):
            actionDetailSection(action, nowUnixSeconds: nowUnix, statusNotice: nil)
          case .expired(let action):
            expiredSection(action, nowUnixSeconds: nowUnix)
          case .unavailable(let reason, let action):
            unavailableSection(reason: reason, action: action, nowUnixSeconds: nowUnix)
          case .error(let message):
            errorSection(message: message)
          }

          OmniHubFormDivider()
          choiceButtons
        }
      }
      .accessibilityElement(children: .contain)
      .accessibilityIdentifier("omnihub-action-card")
    }
    .task(id: "\(actionID)#\(reloadNonce)") {
      await loadActionDetail()
    }
  }

  // MARK: - 加载 / 过期 / 不可用 / 错误状态视图

  private var loadingSection: some View {
    VStack(alignment: .leading, spacing: 8) {
      HStack(spacing: 8) {
        ProgressView()
          .controlSize(.small)
          .tint(OmniHubTheme.accentColor)
        Text("正在加载 OmniHub 资源详情…")
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(.primary)
          .fixedSize(horizontal: false, vertical: true)
      }
      fallbackContextSection
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder
  private func expiredSection(_ action: OmniHubAgentAction?, nowUnixSeconds: Int64) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      statusBanner(
        icon: "clock.badge.exclamationmark.fill",
        tone: OmniHubTheme.danger,
        title: "动作已过期",
        detail: "该待确认动作已超出有效期，请重新检索资源后再生成确认动作。"
      )
      .accessibilityIdentifier("omnihub-action-card-expiry")

      if let action {
        actionMetadataBody(action, nowUnixSeconds: nowUnixSeconds, includeExpiryRow: false)
      } else {
        fallbackContextSection
      }
    }
  }

  @ViewBuilder
  private func unavailableSection(
    reason: String,
    action: OmniHubAgentAction?,
    nowUnixSeconds: Int64
  ) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      statusBanner(
        icon: "exclamationmark.circle.fill",
        tone: OmniHubTheme.warning,
        title: "动作当前不可用",
        detail: reason
      )

      if let action {
        actionMetadataBody(action, nowUnixSeconds: nowUnixSeconds, includeExpiryRow: true)
      } else {
        fallbackContextSection
      }
    }
  }

  private func errorSection(message: String) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      OmniHubFeedbackBanner(tone: .error, message: message)
      fallbackContextSection
      HStack {
        Spacer(minLength: 0)
        Button {
          reloadNonce &+= 1
        } label: {
          Label("重新加载", systemImage: "arrow.clockwise")
            .font(.caption.weight(.semibold))
        }
        .buttonStyle(.bordered)
        .controlSize(.small)
        .tint(OmniHubTheme.accentColor)
      }
    }
  }

  @ViewBuilder
  private var fallbackContextSection: some View {
    if fallbackTitle != nil || !fallbackPrompt.isEmpty {
      VStack(alignment: .leading, spacing: 4) {
        if let fallbackTitle {
          Text(fallbackTitle)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
        }
        if !fallbackPrompt.isEmpty {
          Text(fallbackPrompt)
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
  }

  // MARK: - 就绪详情与安全字段展示

  @ViewBuilder
  private func actionDetailSection(
    _ action: OmniHubAgentAction,
    nowUnixSeconds: Int64,
    statusNotice: String?
  ) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      if let statusNotice {
        OmniHubFeedbackBanner(tone: .info, message: statusNotice)
      }
      actionMetadataBody(action, nowUnixSeconds: nowUnixSeconds, includeExpiryRow: true)
    }
  }

  private func actionMetadataBody(
    _ action: OmniHubAgentAction,
    nowUnixSeconds: Int64,
    includeExpiryRow: Bool
  ) -> some View {
    VStack(alignment: .leading, spacing: 10) {
      headerBadgesRow(action)

      mediaAndCandidateTitleBlock(action)

      specTagsBlock(action)

      statsAndTargetDirectoryBlock(action)

      recommendationBox(action.candidate.recommendation)

      riskAndExpiryBlock(
        action,
        nowUnixSeconds: nowUnixSeconds,
        includeExpiryRow: includeExpiryRow
      )
    }
  }

  private func headerBadgesRow(_ action: OmniHubAgentAction) -> some View {
    OmniHubActionFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
      OmniHubBadge(
        Self.sourceLabel(action.candidate.source),
        tint: Self.sourceTint(action.candidate.source),
        filled: true
      )
      .accessibilityIdentifier("omnihub-action-card-source")

      OmniHubBadge(
        Self.directoryBadgeLabel(action.operation.directoryKind),
        tint: OmniHubTheme.brand
      )

      OmniHubBadge(
        Self.costBadgeLabel(action.candidate.unlockCost),
        tint: action.candidate.unlockCost > 0 ? OmniHubTheme.warning : OmniHubTheme.success
      )
      .accessibilityIdentifier("omnihub-action-card-cost")
    }
  }

  private func mediaAndCandidateTitleBlock(_ action: OmniHubAgentAction) -> some View {
    VStack(alignment: .leading, spacing: 4) {
      Text(Self.formattedMediaSummary(action.media))
        .font(.caption.weight(.semibold))
        .foregroundStyle(.secondary)
        .fixedSize(horizontal: false, vertical: true)

      Text(action.candidate.displayTitle)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(.primary)
        .fixedSize(horizontal: false, vertical: true)
    }
    .frame(maxWidth: .infinity, alignment: .leading)
  }

  @ViewBuilder
  private func specTagsBlock(_ action: OmniHubAgentAction) -> some View {
    let tags = Self.collectSpecTags(for: action.candidate)
    if !tags.isEmpty {
      OmniHubActionFlowLayout(horizontalSpacing: 6, verticalSpacing: 6) {
        ForEach(tags) { tag in
          OmniHubBadge(tag.title, tint: tag.tint)
        }
      }
    }
  }

  private func statsAndTargetDirectoryBlock(_ action: OmniHubAgentAction) -> some View {
    OmniHubActionFlowLayout(horizontalSpacing: 12, verticalSpacing: 6) {
      Label("\(action.candidate.useCount) 次使用", systemImage: "flame")
        .font(.caption)
        .foregroundStyle(.secondary)

      Label(Self.formattedSize(action.candidate.sizeBytes), systemImage: "internaldrive")
        .font(.caption)
        .foregroundStyle(.secondary)

      Label(Self.targetDirectoryText(action.operation), systemImage: "folder.fill")
        .font(.caption)
        .foregroundStyle(.secondary)
    }
  }

  private func recommendationBox(_ recommendation: String) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: "sparkles")
        .font(.caption.weight(.semibold))
        .foregroundStyle(OmniHubTheme.accentColor)
        .padding(.top, 2)
      Text(recommendation)
        .font(.caption)
        .foregroundStyle(.primary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
    .padding(10)
    .background {
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(OmniHubTheme.fieldFill)
        .overlay {
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(OmniHubTheme.fieldBorder, lineWidth: 0.6)
        }
    }
  }

  private func riskAndExpiryBlock(
    _ action: OmniHubAgentAction,
    nowUnixSeconds: Int64,
    includeExpiryRow: Bool
  ) -> some View {
    VStack(alignment: .leading, spacing: 6) {
      let riskSummary = Self.riskSummaryText(
        risk: action.risk,
        unlockCost: action.candidate.unlockCost
      )
      if let riskSummary {
        HStack(alignment: .top, spacing: 6) {
          Image(systemName: "exclamationmark.shield.fill")
            .font(.caption)
            .foregroundStyle(OmniHubTheme.warning)
            .padding(.top, 1)
          Text(riskSummary)
            .font(.caption2.weight(.medium))
            .foregroundStyle(OmniHubTheme.warning)
            .fixedSize(horizontal: false, vertical: true)
        }
      }

      if includeExpiryRow {
        let remaining = action.expiresAt - nowUnixSeconds
        let isExpiringSoon = remaining <= 120
        let isAlreadyExpired = action.state == .expired || remaining <= 0
        HStack(alignment: .top, spacing: 6) {
          Image(systemName: isAlreadyExpired ? "clock.badge.exclamationmark" : "clock")
            .font(.caption)
            .foregroundStyle(
              isAlreadyExpired
                ? OmniHubTheme.danger : (isExpiringSoon ? OmniHubTheme.warning : .secondary)
            )
            .padding(.top, 1)
          Text(Self.expiryLabel(expiresAt: action.expiresAt, nowUnixSeconds: nowUnixSeconds))
            .font(.caption2.weight(.medium))
            .foregroundStyle(
              isAlreadyExpired
                ? OmniHubTheme.danger : (isExpiringSoon ? OmniHubTheme.warning : .secondary)
            )
            .fixedSize(horizontal: false, vertical: true)
        }
        .accessibilityIdentifier("omnihub-action-card-expiry")
      }

      let trimmedFallback = action.fallbackReason?.trimmingCharacters(in: .whitespacesAndNewlines)
      if let fallbackReason = trimmedFallback, !fallbackReason.isEmpty {
        HStack(alignment: .top, spacing: 6) {
          Image(systemName: "info.circle")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.top, 1)
          Text(fallbackReason)
            .font(.caption2)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
      }
    }
    .padding(9)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(OmniHubTheme.warning.opacity(0.08))
        .overlay {
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(OmniHubTheme.warning.opacity(0.22), lineWidth: 0.6)
        }
    }
  }

  private func statusBanner(
    icon: String,
    tone: Color,
    title: String,
    detail: String
  ) -> some View {
    HStack(alignment: .top, spacing: 8) {
      Image(systemName: icon)
        .font(.subheadline.weight(.semibold))
        .foregroundStyle(tone)
        .padding(.top, 1)
      VStack(alignment: .leading, spacing: 2) {
        Text(title)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(tone)
          .fixedSize(horizontal: false, vertical: true)
        Text(detail)
          .font(.caption)
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
      }
    }
    .padding(10)
    .frame(maxWidth: .infinity, alignment: .leading)
    .background {
      RoundedRectangle(cornerRadius: 10, style: .continuous)
        .fill(tone.opacity(0.10))
        .overlay {
          RoundedRectangle(cornerRadius: 10, style: .continuous)
            .strokeBorder(tone.opacity(0.26), lineWidth: 0.6)
        }
    }
  }

  // MARK: - 异步数据加载

  private func loadActionDetail() async {
    loadState = .loading
    let nextState = await provider.loadState(
      actionID: actionID,
      nowUnixSeconds: Int64(Date().timeIntervalSince1970)
    )
    guard !Task.isCancelled else { return }
    loadState = nextState
  }

  // MARK: - 纯展示文本与标签投影

  private struct SpecTagItem: Identifiable {
    let id: String
    let title: String
    let tint: Color?
  }

  private static func sourceLabel(_ source: OmniHubAgentCandidateSource) -> String {
    switch source {
    case .dian115: return "癫影 115"
    case .pansou: return "PanSou"
    }
  }

  private static func sourceTint(_ source: OmniHubAgentCandidateSource) -> Color {
    switch source {
    case .dian115: return OmniHubTheme.info
    case .pansou: return OmniHubTheme.cyan
    }
  }

  private static func directoryBadgeLabel(_ kind: OmniHubAgentMediaType) -> String {
    switch kind {
    case .movie: return "电影目录"
    case .tv: return "剧集目录"
    }
  }

  private static func targetDirectoryText(_ operation: OmniHubAgentOperation) -> String {
    let targetName = operation.target == .pan115 ? "115 网盘" : operation.target.rawValue
    let dirName = operation.directoryKind == .movie ? "电影目录" : "剧集目录"
    return "\(targetName) · \(dirName)"
  }

  private static func costBadgeLabel(_ cost: Int) -> String {
    cost > 0 ? "消耗 \(cost) 积分" : "免积分"
  }

  private static func formattedMediaSummary(_ media: OmniHubAgentMedia) -> String {
    var parts: [String] = [media.mediaType == .movie ? "电影" : "剧集", media.title]
    if let year = media.year {
      parts.append("(\(year))")
    }
    if let season = media.season {
      parts.append("S\(String(format: "%02d", season))")
    }
    return parts.joined(separator: " ")
  }

  private static func formattedSize(_ sizeBytes: Int64) -> String {
    guard sizeBytes > 0 else { return "未知大小" }
    let units = ["B", "KB", "MB", "GB", "TB"]
    var value = Double(sizeBytes)
    var index = 0
    while value >= 1024.0 && index < units.count - 1 {
      value /= 1024.0
      index += 1
    }
    if index == 0 {
      return "\(Int(value)) B"
    }
    return String(format: "%.2f %@", value, units[index])
  }

  private static func collectSpecTags(for candidate: OmniHubAgentCandidate) -> [SpecTagItem] {
    var tags: [SpecTagItem] = []
    tags.append(SpecTagItem(id: "size", title: formattedSize(candidate.sizeBytes), tint: nil))
    if let resolution = candidate.resolution?.trimmingCharacters(in: .whitespacesAndNewlines),
      !resolution.isEmpty
    {
      let is4K = resolution.lowercased().contains("4k") || resolution.contains("2160")
      tags.append(
        SpecTagItem(
          id: "res-\(resolution)",
          title: resolution,
          tint: is4K ? OmniHubTheme.warning : OmniHubTheme.info
        )
      )
    }
    if candidate.hasChineseSubtitle {
      tags.append(SpecTagItem(id: "subtitle", title: "中字", tint: OmniHubTheme.success))
    }
    if let hdr = candidate.hdr?.trimmingCharacters(in: .whitespacesAndNewlines), !hdr.isEmpty {
      tags.append(SpecTagItem(id: "hdr-\(hdr)", title: hdr, tint: OmniHubTheme.pink))
    }
    if let videoCodec = candidate.videoCodec?.trimmingCharacters(in: .whitespacesAndNewlines),
      !videoCodec.isEmpty
    {
      tags.append(SpecTagItem(id: "v-\(videoCodec)", title: videoCodec, tint: nil))
    }
    if let audioCodec = candidate.audioCodec?.trimmingCharacters(in: .whitespacesAndNewlines),
      !audioCodec.isEmpty
    {
      tags.append(SpecTagItem(id: "a-\(audioCodec)", title: audioCodec, tint: nil))
    }
    return tags
  }

  private static func riskSummaryText(risk: OmniHubAgentRisk, unlockCost: Int) -> String? {
    var items: [String] = []
    if risk.spendsPoints {
      items.append(unlockCost > 0 ? "解锁将消耗 \(unlockCost) 积分" : "操作可能消耗积分")
    }
    if risk.writesRemoteFiles {
      items.append("确认后将写入远端 115 网盘目录")
    }
    guard !items.isEmpty else { return nil }
    return items.joined(separator: " · ")
  }

  private static func expiryLabel(expiresAt: Int64, nowUnixSeconds: Int64) -> String {
    let remaining = expiresAt - nowUnixSeconds
    if remaining <= 0 {
      return "已超过有效期"
    }
    let minutes = remaining / 60
    let seconds = remaining % 60
    if minutes >= 1 {
      return "有效期剩余 \(minutes) 分 \(seconds) 秒"
    }
    return "有效期剩余 \(seconds) 秒"
  }
}

/// 自适应流式折行布局：兼容紧凑手机、iPad 与无障碍大字号，避免标签截断或横向溢出。
private struct OmniHubActionFlowLayout: Layout {
  var horizontalSpacing: CGFloat = 6
  var verticalSpacing: CGFloat = 6

  func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
    let maxWidth = proposal.width ?? .infinity
    let result = arrange(maxWidth: maxWidth, subviews: subviews)
    return result.size
  }

  func placeSubviews(
    in bounds: CGRect,
    proposal: ProposedViewSize,
    subviews: Subviews,
    cache: inout ()
  ) {
    let result = arrange(maxWidth: bounds.width, subviews: subviews)
    for (index, subview) in subviews.enumerated() where index < result.origins.count {
      let origin = result.origins[index]
      subview.place(
        at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
        proposal: ProposedViewSize(
          width: min(result.sizes[index].width, bounds.width),
          height: result.sizes[index].height
        )
      )
    }
  }

  private func arrange(
    maxWidth: CGFloat,
    subviews: Subviews
  ) -> (size: CGSize, origins: [CGPoint], sizes: [CGSize]) {
    let effectiveMaxWidth = maxWidth.isFinite && maxWidth > 0 ? maxWidth : .greatestFiniteMagnitude
    var origins: [CGPoint] = []
    var sizes: [CGSize] = []
    var cursorX: CGFloat = 0
    var cursorY: CGFloat = 0
    var rowHeight: CGFloat = 0
    var contentWidth: CGFloat = 0

    for subview in subviews {
      let idealSize = subview.sizeThatFits(
        ProposedViewSize(width: effectiveMaxWidth, height: nil)
      )
      let itemWidth = min(idealSize.width, effectiveMaxWidth)
      let itemSize = CGSize(width: itemWidth, height: idealSize.height)

      if cursorX > 0 && cursorX + itemWidth > effectiveMaxWidth {
        cursorX = 0
        cursorY += rowHeight + verticalSpacing
        rowHeight = 0
      }

      origins.append(CGPoint(x: cursorX, y: cursorY))
      sizes.append(itemSize)

      cursorX += itemWidth + horizontalSpacing
      rowHeight = max(rowHeight, itemSize.height)
      contentWidth = max(contentWidth, cursorX - horizontalSpacing)
    }

    let totalHeight = origins.isEmpty ? 0 : cursorY + rowHeight
    let finalWidth = maxWidth.isFinite ? maxWidth : contentWidth
    return (CGSize(width: finalWidth, height: totalHeight), origins, sizes)
  }
}
