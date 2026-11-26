import SwiftUI

/// OmniHub 视觉设计桥接层：本文件是 `ios/MoviePilot/OmniHub/**` 中唯一允许引用 `NativeDesignSystem`
/// 及宿主视觉布局辅助的隔离边界，保证上游变更视觉系统时仅需调整本文件。
@MainActor
enum OmniHubTheme {
  static let success: Color = NativeTheme.success
  static let warning: Color = NativeTheme.warning
  static let danger: Color = NativeTheme.danger
  static let info: Color = NativeTheme.info
  static let brand: Color = NativeTheme.brand
  static let pink: Color = NativeTheme.pink
  static let cyan: Color = NativeTheme.cyan

  static let chipFill: Color = NativeTheme.chipFill
  static let chipBorder: Color = NativeTheme.chipBorder
  static let chipText: Color = NativeTheme.chipText
  static let badgeFill: Color = NativeTheme.badgeFill
  static let badgeMutedText: Color = NativeTheme.badgeMutedText
  static let fieldFill: Color = NativeTheme.fieldFill
  static let fieldBorder: Color = NativeTheme.fieldBorder
  static let divider: Color = NativeTheme.divider

  static var accentColor: Color {
    NativeAppearanceStore.shared.accentColor
  }

  static var isIPad: Bool {
    NativeDeviceLayout.isIPad
  }

  static func resolvedContainerWidth(_ tracked: CGFloat) -> CGFloat {
    NativeDeviceLayout.resolvedContainerWidth(tracked)
  }

  static func horizontalMargin(for width: CGFloat) -> CGFloat {
    NativeDeviceLayout.horizontalMargin(for: width)
  }

  static func isWideCanvas(_ width: CGFloat) -> Bool {
    NativeDeviceLayout.isWideCanvas(width)
  }

  static func cardGridCount(for width: CGFloat, isAccessibilitySize: Bool) -> Int {
    NativeDeviceLayout.cardGridCount(for: width, isAccessibilitySize: isAccessibilitySize)
  }

  static var defaultMargin: CGFloat {
    CinematicStyle.margin
  }

  static var panelRadius: CGFloat {
    CinematicStyle.radius
  }
}

/// 统一动态流光背景（弹窗内自动透明以透出原生玻璃底面）。
@MainActor
struct OmniHubBackground: View {
  var body: some View {
    CinematicBackground()
  }
}

/// 统一透明玻璃卡片面板。
@MainActor
struct OmniHubPanel<Content: View>: View {
  private let padding: CGFloat
  private let showsShadow: Bool
  private let content: Content

  init(
    padding: CGFloat = 16,
    showsShadow: Bool = true,
    @ViewBuilder content: () -> Content
  ) {
    self.padding = padding
    self.showsShadow = showsShadow
    self.content = content()
  }

  var body: some View {
    CinematicPanel(padding: padding, showsShadow: showsShadow) {
      content
    }
  }
}

/// 统一自适应小角标。
@MainActor
struct OmniHubBadge: View {
  let text: String
  let tint: Color?
  let filled: Bool

  init(_ text: String, tint: Color? = nil, filled: Bool = false) {
    self.text = text
    self.tint = tint
    self.filled = filled
  }

  var body: some View {
    NativeAdaptiveBadge(text, tint: tint, filled: filled)
  }
}

/// 统一自适应筛选/切换胶囊。
@MainActor
struct OmniHubPill: View {
  let title: String
  let symbol: String?
  let isSelected: Bool
  let tint: Color?

  init(_ title: String, symbol: String? = nil, isSelected: Bool, tint: Color? = nil) {
    self.title = title
    self.symbol = symbol
    self.isSelected = isSelected
    self.tint = tint
  }

  var body: some View {
    NativeAdaptivePill(title, symbol: symbol, isSelected: isSelected, tint: tint)
  }
}

/// 统一胶囊主操作按钮。
@MainActor
struct OmniHubPrimaryButton: View {
  let title: String
  let symbol: String
  let action: () -> Void

  init(_ title: String, symbol: String, action: @escaping () -> Void) {
    self.title = title
    self.symbol = symbol
    self.action = action
  }

  var body: some View {
    CinematicPrimaryAction(title: title, symbol: symbol, action: action)
  }
}

/// 统一玻璃表单分组容器。
@MainActor
struct OmniHubFormSection<Content: View>: View {
  private let title: String?
  private let footer: String?
  private let content: Content

  init(_ title: String? = nil, footer: String? = nil, @ViewBuilder content: () -> Content) {
    self.title = title
    self.footer = footer
    self.content = content()
  }

  var body: some View {
    CinematicFormSection(title, footer: footer) {
      content
    }
  }
}

/// 统一玻璃表单行。
@MainActor
struct OmniHubFormRow<Content: View>: View {
  private let symbol: String?
  private let content: Content

  init(symbol: String? = nil, @ViewBuilder content: () -> Content) {
    self.symbol = symbol
    self.content = content()
  }

  var body: some View {
    CinematicFormRow(symbol: symbol) {
      content
    }
  }
}

/// 统一玻璃表单细分隔线。
@MainActor
struct OmniHubFormDivider: View {
  var body: some View {
    CinematicFormDivider()
  }
}

/// 统一内联反馈提示条（成功/警告/错误/信息）。
@MainActor
struct OmniHubFeedbackBanner: View {
  @MainActor
  enum Tone {
    case info
    case success
    case warning
    case error

    var color: Color {
      switch self {
      case .info: return OmniHubTheme.info
      case .success: return OmniHubTheme.success
      case .warning: return OmniHubTheme.warning
      case .error: return OmniHubTheme.danger
      }
    }

    var symbol: String {
      switch self {
      case .info: return "info.circle.fill"
      case .success: return "checkmark.circle.fill"
      case .warning: return "exclamationmark.triangle.fill"
      case .error: return "xmark.octagon.fill"
      }
    }
  }

  let tone: Tone
  let message: String
  var onDismiss: (() -> Void)? = nil

  var body: some View {
    OmniHubPanel(padding: 12, showsShadow: false) {
      HStack(alignment: .top, spacing: 10) {
        Image(systemName: tone.symbol)
          .font(.subheadline.weight(.semibold))
          .foregroundStyle(tone.color)
        Text(message)
          .font(.footnote)
          .foregroundStyle(.primary)
          .frame(maxWidth: .infinity, alignment: .leading)
          .fixedSize(horizontal: false, vertical: true)
        if let onDismiss {
          Button(action: onDismiss) {
            Image(systemName: "xmark")
              .font(.caption.weight(.semibold))
              .foregroundStyle(.secondary)
              .padding(4)
          }
          .buttonStyle(.plain)
          .accessibilityLabel("关闭提示")
        }
      }
    }
  }
}

/// 统一文本输入容器装饰。
@MainActor
struct OmniHubInputFieldModifier: ViewModifier {
  func body(content: Content) -> some View {
    content
      .padding(.horizontal, 12)
      .padding(.vertical, 10)
      .background {
        RoundedRectangle(cornerRadius: 12, style: .continuous)
          .fill(OmniHubTheme.fieldFill)
          .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
              .strokeBorder(OmniHubTheme.fieldBorder, lineWidth: 0.7)
          }
      }
  }
}

extension View {
  /// 应用原生通透玻璃弹窗底面。
  func omniGlassSheet() -> some View {
    nativeGlassSheet()
  }

  /// 应用 iPad 宽敞表单尺寸。
  func omniAdaptiveSheetSizing() -> some View {
    nativeAdaptiveSheetSizing()
  }

  /// 应用跨版本自适应顶部导航栏。
  func omniTopNavigationBar() -> some View {
    nativeTopNavigationBar()
  }

  /// 应用顶部柔和滚动边缘过渡。
  func omniSoftTopScrollEdge() -> some View {
    modifier(NativeSoftTopScrollEdge())
  }

  /// 实时追踪容器可见宽度。
  func omniTrackContainerWidth(_ width: Binding<CGFloat>) -> some View {
    nativeTrackContainerWidth(width)
  }

  /// 应用全局主题强调色与深浅色方案。
  func omniAppearanceRoot() -> some View {
    nativeAppearanceRoot()
  }

  /// 多选菜单点选后保持展开。
  func omniKeepsMenuOpen() -> some View {
    nativeKeepsMenuOpen()
  }

  /// 统一输入框圆角底纹与边框。
  func omniInputFieldStyle() -> some View {
    modifier(OmniHubInputFieldModifier())
  }
}
