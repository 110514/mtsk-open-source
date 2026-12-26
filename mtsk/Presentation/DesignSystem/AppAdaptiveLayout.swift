import SwiftUI

/// 短标题与值、成对操作共用。只放无状态标签或按钮，不在候选布局内创建输入框或加载任务。
struct AppAdaptivePair<First: View, Second: View>: View {
    enum Arrangement {
        case labelAndValue
        case actions
    }

    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.windowMetrics) private var window

    private let arrangement: Arrangement
    private let first: First
    private let second: Second

    init(
        _ arrangement: Arrangement = .labelAndValue,
        @ViewBuilder first: () -> First,
        @ViewBuilder second: () -> Second
    ) {
        self.arrangement = arrangement
        self.first = first()
        self.second = second()
    }

    @ViewBuilder
    var body: some View {
        if typeSize.isAccessibilitySize {
            stacked
        } else if #available(iOS 16.0, *) {
            // 按实际容器的提议宽度选择，表单、弹窗和分屏不依赖设备型号。
            ViewThatFits(in: .horizontal) {
                inline
                stacked
            }
        } else if window.width < 360 || typeSize >= .xxLarge {
            stacked
        } else {
            inline
        }
    }

    private var inline: some View {
        HStack(spacing: arrangement == .actions ? AppSpacing.compact : 0) {
            first
            if arrangement == .labelAndValue {
                Spacer(minLength: AppSpacing.compact)
            }
            second
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var stacked: some View {
        VStack(
            alignment: arrangement == .actions ? .center : .leading,
            spacing: arrangement == .actions ? AppSpacing.small : AppSpacing.xSmall
        ) {
            first
            second
        }
        .frame(maxWidth: .infinity, alignment: arrangement == .actions ? .center : .leading)
        .fixedSize(horizontal: false, vertical: true)
    }
}

extension View {
    /// 给控件实际预留点击空间，避免与相邻操作的热区重叠。放在 Button 的 label 内。
    func appControlTarget() -> some View {
        frame(minWidth: AppControlMetrics.minimumTouchTarget, minHeight: AppControlMetrics.minimumTouchTarget)
            .contentShape(Rectangle())
    }

    func appActionLabel(horizontalPadding: CGFloat) -> some View {
        multilineTextAlignment(.center)
            .padding(.horizontal, horizontalPadding)
            .padding(.vertical, 10)
            .appControlTarget()
    }
}
