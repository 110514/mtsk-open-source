import SwiftUI

/// 详情页共享统计区：展示书源 `ruleBookInfo.statistics` 解析出的统计值。
/// 经典详情用分区标题包裹，纸墨/夜阑详情用卡片包裹；本控件只负责等宽指标排版和无障碍读数。
struct BookDetailStatisticsGrid: View {
    let items: [BookStatisticItem]

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(items) { item in
                VStack(spacing: 3) {
                    Text(item.displayValue)
                        .appFont(size: 16, weight: .semibold)
                        .foregroundStyle(InkPaper.ink)
                        .monospacedDigit()
                        .lineLimit(1)
                        .minimumScaleFactor(0.58)
                    Text(item.title)
                        .appFont(size: 11.5)
                        .foregroundStyle(InkPaper.inkSecondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .frame(maxWidth: .infinity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("\(item.title) \(item.rawValue)")
                .accessibilityIdentifier("detail.statistics.\(item.key)")
            }
        }
        .accessibilityIdentifier("detail.statistics.grid")
    }
}
