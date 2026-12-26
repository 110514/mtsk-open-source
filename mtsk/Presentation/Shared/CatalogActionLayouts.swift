import SwiftUI

// 目录页快捷操作条的纯标签外观，不含 Button 与无障碍标识。
// 所有 Button、禁用条件、触感反馈、无障碍标签与测试标识由 CatalogPageView 的共享触发器维护。

struct CatalogReaderQuickActionLabel: View {
    let systemImage: String
    var title: String? = nil
    let foreground: Color
    var isDisabled: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: systemImage)
                .font(.system(size: 14, weight: .medium))
            if let title, !title.isEmpty {
                Text(title)
                    .appChromeFont(size: 13, weight: .medium)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
        }
        .foregroundStyle(foreground)
        .opacity(isDisabled ? 0.36 : 1)
        .padding(.horizontal, title == nil ? 0 : 7)
        .appControlTarget()
    }
}
