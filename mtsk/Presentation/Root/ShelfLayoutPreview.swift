import SwiftUI
import UIKit

enum ShelfPreviewSample: String, CaseIterable, Identifiable {
    case regular, longTitle, pdf, missing
    var id: String { rawValue }

    var title: String {
        switch self {
        case .regular: return String(localized: "普通书籍")
        case .longTitle: return String(localized: "长书名与长章节")
        case .pdf: return String(localized: "本地 PDF")
        case .missing: return String(localized: "信息不全")
        }
    }

    var values: ShelfCustomRowValues {
        switch self {
        case .regular:
            return ShelfCustomRowValues(title: "长宁夜雨", author: "沈知微", readingPosition: "第 18 章 旧伞",
                                        percentage: 0.3642, latestChapter: "第 48 章 渡口", unreadCount: 30,
                                        updateStatus: String(localized: "更新开启"), bookType: String(localized: "文本"))
        case .longTitle:
            return ShelfCustomRowValues(title: "长宁夜雨之南城旧事与一封漂洋过海的家书", author: "檐下听雨的旅人",
                                        readingPosition: "第 109 章 从旧渡口一路向北，直到灯火阑珊处",
                                        percentage: 0.8721, latestChapter: "第 125 章 一场迟到了十年的重逢与久别后的第一场雨",
                                        unreadCount: 16, updateStatus: String(localized: "停更"), bookType: String(localized: "漫画"))
        case .pdf:
            return ShelfCustomRowValues(title: "江南园林图录", readingPosition: "第 126 页", percentage: 0.625, bookType: "PDF")
        case .missing:
            return ShelfCustomRowValues(title: "山间来信")
        }
    }
}

struct ShelfLayoutPreview: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    let width: CGFloat
    let presentation: ShelfRowPresentation
    let sample: ShelfPreviewSample
    var selected: ShelfCustomField?
    var select: ((ShelfCustomField) -> Void)?

    static var backgroundColor: Color { ShelfCustomizationTheme.page }

    var body: some View {
        ShelfCustomListRow(presentation: presentation, highlightedField: selected, selectField: select) {
            ShelfPreviewCover(title: String(sample.values.title.prefix(4)))
        }
        // 多字段行的内容宽度可超出列宽，预览与真实书架都只在列内横向滚动。
        .frame(width: ShelfCustomRowMetrics.columnWidth(width, size: typeSize))
        .frame(maxWidth: .infinity)
        .background(Self.backgroundColor)
    }
}

/// 编辑器内的书封预览尺寸：按真实网格度量排版后整体等比缩小，单张卡片（封面 + 文字区）
/// 不超过高度预算，使书封模式编辑页的预览区高度与列表模式接近；弹层预览也共用同一预算。
enum ShelfCoverPreviewMetrics {
    /// 单张预览卡片高度预算：贴近列表预览 108pt 的行高，给每行书籍量 1–5 本留出可读尺寸。
    static let cardHeightBudget: CGFloat = 120
    /// 封面与文字区间距，与书封卡片一致。
    static let coverTextSpacing: CGFloat = 6
    /// 预览行左右至少保留的边距。
    static let horizontalInset: CGFloat = 16

    /// 一次预览的共用度量：真实网格布局、各示例卡片的文字排版与统一缩放比例。
    struct Stage {
        let layout: BookshelfCoverGridLayout
        let presentations: [ShelfRowPresentation]
        let scale: CGFloat

        /// 单张卡片缩放后的占位尺寸（`scaleEffect` 不改变布局尺寸，需要显式占位）。
        func scaledCardSize(at index: Int) -> CGSize {
            CGSize(
                width: layout.itemWidth * scale,
                height: ShelfCoverPreviewMetrics.cardHeight(
                    itemHeight: layout.itemHeight, textHeight: presentations[index].layout.infoHeight
                ) * scale
            )
        }
    }

    /// 编辑页顶部预览：一行展示 `layout.columnCount` 张卡片，缩放同时照顾高度预算与整行宽度。
    @MainActor
    static func rowStage(viewportWidth: CGFloat, configuration: BookshelfRowCustomizationConfiguration,
                         samples: [ShelfPreviewSample], size: DynamicTypeSize) -> Stage {
        makeStage(viewportWidth: viewportWidth, configuration: configuration, samples: samples, size: size,
                  columnCount: { $0.columnCount }, columnSpacing: { $0.columnSpacing })
    }

    /// 样式弹层里的单张预览：只按单卡尺寸缩放，不受每行书籍量的其它列约束。
    @MainActor
    static func singleStage(viewportWidth: CGFloat, configuration: BookshelfRowCustomizationConfiguration,
                            sample: ShelfPreviewSample, size: DynamicTypeSize) -> Stage {
        makeStage(viewportWidth: viewportWidth, configuration: configuration, samples: [sample], size: size,
                  columnCount: { _ in 1 }, columnSpacing: { _ in 0 })
    }

    @MainActor
    private static func makeStage(viewportWidth: CGFloat, configuration: BookshelfRowCustomizationConfiguration,
                                  samples: [ShelfPreviewSample], size: DynamicTypeSize,
                                  columnCount: (BookshelfCoverGridLayout) -> Int,
                                  columnSpacing: (BookshelfCoverGridLayout) -> CGFloat) -> Stage {
        let appearance = ShelfCoverAppearanceKind.active
        let layout = BookshelfCoverGridLayout.resolve(
            viewportWidth: viewportWidth, appearance: appearance,
            isAccessibilitySize: size.isAccessibilitySize, booksPerRow: configuration.booksPerRow
        )
        let presentations = samples.prefix(columnCount(layout)).map { sample in
            ShelfCoverTextMetrics.presentation(
                viewportWidth: viewportWidth, appearance: appearance, itemWidth: layout.itemWidth,
                size: size, configuration: configuration, values: sample.values
            )
        }
        let scale = resolvedScale(
            itemWidth: layout.itemWidth, itemHeight: layout.itemHeight,
            columnCount: columnCount(layout), columnSpacing: columnSpacing(layout),
            maxTextHeight: presentations.map(\.layout.infoHeight).max() ?? 0,
            maxRowWidth: max(1, viewportWidth - 2 * horizontalInset)
        )
        return Stage(layout: layout, presentations: presentations, scale: scale)
    }

    static func cardHeight(itemHeight: CGFloat, textHeight: CGFloat) -> CGFloat {
        itemHeight + coverTextSpacing + max(0, textHeight)
    }

    /// 高度优先压进预算，其次保证整行不超出可用宽度；本身已足够紧凑的小卡片（4–5 本/行）保持原尺寸不放大。
    static func resolvedScale(itemWidth: CGFloat, itemHeight: CGFloat, columnCount: Int, columnSpacing: CGFloat,
                              maxTextHeight: CGFloat, maxRowWidth: CGFloat) -> CGFloat {
        let columns = CGFloat(max(1, columnCount))
        let rowWidth = columns * itemWidth + (columns - 1) * max(0, columnSpacing)
        let heightScale = cardHeightBudget / cardHeight(itemHeight: itemHeight, textHeight: maxTextHeight)
        let widthScale = maxRowWidth > 0 ? maxRowWidth / rowWidth : 1
        guard rowWidth > 0, heightScale.isFinite, widthScale.isFinite else { return 1 }
        return min(1, heightScale, widthScale)
    }
}

/// 书封模式预览：只展示一行（列数 = 当前每行书籍量）示例卡片，按真实网格度量排版后整体等比缩小到
/// 固定高度预算内；封面比例、文字排版与对齐均与真实卡片一致，点预览里的字段仍可选中有高亮。
struct ShelfCoverLayoutPreview: View {
    let viewportWidth: CGFloat
    let configuration: BookshelfRowCustomizationConfiguration
    let samples: [ShelfPreviewSample]
    var selected: ShelfCustomField?
    var select: ((ShelfCustomField) -> Void)?
    @Environment(\.dynamicTypeSize) private var typeSize

    static var backgroundColor: Color { ShelfCustomizationTheme.page }

    var body: some View {
        let stage = ShelfCoverPreviewMetrics.rowStage(
            viewportWidth: viewportWidth, configuration: configuration, samples: samples, size: typeSize
        )
        HStack(alignment: .top, spacing: stage.layout.columnSpacing * stage.scale) {
            ForEach(stage.presentations.indices, id: \.self) { index in
                let cardSize = stage.scaledCardSize(at: index)
                ShelfCoverPreviewCard(sample: samples[index], paletteIndex: index, preset: stage.layout.preset,
                                      presentation: stage.presentations[index], selected: selected, select: select)
                    .scaleEffect(stage.scale, anchor: .topLeading)
                    .frame(width: cardSize.width, height: cardSize.height, alignment: .topLeading)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 6)
        .background(Self.backgroundColor)
    }
}

/// 字段样式弹层里的单张书封预览：与编辑页预览同样等比缩小，避免每行 1–2 本时把弹层内容顶出屏幕。
struct ShelfCoverSinglePreview: View {
    let viewportWidth: CGFloat
    let configuration: BookshelfRowCustomizationConfiguration
    let sample: ShelfPreviewSample
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let stage = ShelfCoverPreviewMetrics.singleStage(
            viewportWidth: viewportWidth, configuration: configuration, sample: sample, size: typeSize
        )
        let cardSize = stage.scaledCardSize(at: 0)
        ShelfCoverPreviewCard(sample: sample, paletteIndex: 1, preset: stage.layout.preset,
                              presentation: stage.presentations[0], selected: nil, select: nil)
            .scaleEffect(stage.scale, anchor: .topLeading)
            .frame(width: cardSize.width, height: cardSize.height, alignment: .topLeading)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(ShelfCoverLayoutPreview.backgroundColor)
    }
}

struct ShelfCoverPreviewCard: View {
    let sample: ShelfPreviewSample
    let paletteIndex: Int
    let preset: AppBookCoverPreset
    let presentation: ShelfRowPresentation
    var selected: ShelfCustomField?
    var select: ((ShelfCustomField) -> Void)?

    private static let palette: [(Color, Color)] = [
        (Color(red: 0.18, green: 0.43, blue: 0.40), Color(red: 0.07, green: 0.25, blue: 0.24)),
        (Color(red: 0.24, green: 0.35, blue: 0.54), Color(red: 0.12, green: 0.18, blue: 0.31)),
        (Color(red: 0.54, green: 0.35, blue: 0.48), Color(red: 0.29, green: 0.17, blue: 0.27)),
        (Color(red: 0.85, green: 0.59, blue: 0.29), Color(red: 0.60, green: 0.35, blue: 0.15))
    ]

    var body: some View {
        let colors = Self.palette[paletteIndex % Self.palette.count]
        VStack(alignment: .leading, spacing: ShelfCoverPreviewMetrics.coverTextSpacing) {
            ShelfPreviewCover(title: String(sample.values.title.prefix(4)),
                              width: preset.width, height: preset.height, radius: preset.cornerRadius,
                              topColor: colors.0, bottomColor: colors.1)
            ShelfRowFieldsView(presentation: presentation, highlightedField: selected, selectField: select,
                               accessibilityPrefix: "bookshelf.customization.cover.preview")
        }
        .frame(width: preset.width, alignment: .leading)
    }
}

private struct ShelfPreviewCover: View {
    let title: String
    var width: CGFloat = ShelfCustomRowMetrics.coverWidth
    var height: CGFloat = ShelfCustomRowMetrics.coverHeight
    var radius: CGFloat = 4
    var topColor = Color(red: 0.04, green: 0.31, blue: 0.28)
    var bottomColor = Color(red: 0.02, green: 0.21, blue: 0.19)

    var body: some View {
        GeometryReader { proxy in
            let w = proxy.size.width
            let h = proxy.size.height
            ZStack(alignment: .topLeading) {
                LinearGradient(colors: [topColor, bottomColor], startPoint: .topLeading, endPoint: .bottomTrailing)
                Circle().fill(Color(red: 0.99, green: 0.92, blue: 0.73).opacity(0.9))
                    .frame(width: w * 0.35, height: w * 0.35)
                    .offset(x: w * 0.52, y: h * 0.16)
                Path { p in
                    p.move(to: CGPoint(x: 0, y: h * 0.77))
                    p.addLine(to: CGPoint(x: w * 0.37, y: h * 0.57))
                    p.addLine(to: CGPoint(x: w * 0.45, y: h * 0.61))
                    p.addLine(to: CGPoint(x: w * 0.70, y: h * 0.36))
                    p.addLine(to: CGPoint(x: w, y: h * 0.63))
                    p.addLine(to: CGPoint(x: w, y: h))
                    p.addLine(to: CGPoint(x: 0, y: h))
                }.fill(Color(red: 0.24, green: 0.56, blue: 0.48).opacity(0.65))
                Rectangle().fill(Color.white.opacity(0.3)).frame(width: 1).offset(x: w * 0.08)
                Text(title.map { String($0) }.joined(separator: "\n"))
                    .font(.system(size: max(9, min(18, w * 0.155)), weight: .medium, design: .serif))
                    .foregroundStyle(.white)
                    .padding(.leading, w * 0.18)
                    .padding(.top, h * 0.06)
                    .lineLimit(4)
            }
            .frame(width: w, height: h)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: radius, style: .continuous))
        .accessibilityHidden(true)
    }
}

struct ShelfLayoutThumbnail: View {
    let lines: [ShelfLine]

    var body: some View {
        HStack(spacing: 5) {
            RoundedRectangle(cornerRadius: 2)
                .fill(ShelfCustomizationTheme.text.opacity(0.2))
                .frame(width: 21, height: 30)
            VStack(alignment: .leading, spacing: lines.count > 5 ? 1 : 3) {
                ForEach(lines.indices, id: \.self) { index in
                    thumbnailLine(lines[index])
                        .frame(height: lines.count > 5 ? 1.5 : 3)
                }
            }
            .frame(width: 46, alignment: .leading)
        }
        .accessibilityHidden(true)
    }

    private func thumbnailLine(_ line: ShelfLine) -> some View {
        let fields = line.fields
        let trailing = line.trailing.flatMap { fields.contains($0) ? $0 : nil }
        let widths = widths(for: fields, trailing: trailing)
        return HStack(spacing: 2) {
            ForEach(fields.indices, id: \.self) { offset in
                let field = fields[offset]
                if field == trailing { Spacer(minLength: 1) }
                Capsule()
                    .fill(ShelfCustomizationTheme.text.opacity(field == .title ? 0.88 : 0.4))
                    .frame(width: widths[offset], height: lines.count > 5 ? 1.5 : 3)
            }
        }
    }

    private func widths(for fields: [ShelfCustomField], trailing: ShelfCustomField?) -> [CGFloat] {
        let count = fields.count
        guard count > 0 else { return [] }
        let gaps = CGFloat(max(0, count - 1)) * 2 + (trailing == nil ? 0 : 3)
        let available = max(6, 46 - gaps)
        let weights: [CGFloat] = fields.map { field in
            if field == .title { return 2.1 }
            if field == .percentage || field == .latestChapter { return 1.35 }
            if field == trailing { return 1.1 }
            return 1
        }
        let total = max(1, weights.reduce(0, +))
        return weights.map { max(2, available * $0 / total) }
    }
}

/// 书封样式示意图：上方封面色块，下方横条与封面同宽；横条长度按真实示例文字测量，
/// 位置按真实布局引擎算出的字段对齐（靠左 / 居中 / 靠右）、换行与行距摆放。
/// 缩略图取与列表缩略图（封面 21×30）同一量级的紧凑尺寸，样式卡片高度与列表模式接近。
struct ShelfCoverLayoutThumbnail: View {
    let configuration: BookshelfRowCustomizationConfiguration
    @Environment(\.dynamicTypeSize) private var typeSize

    static let thumbWidth: CGFloat = 28

    private struct Bar: Identifiable {
        let id: Int
        let x: CGFloat
        let y: CGFloat
        let width: CGFloat
        let height: CGFloat
        let color: UIColor
        let opacity: Double
    }

    var body: some View {
        let appearance = ShelfCoverAppearanceKind.active
        let thumbWidth = Self.thumbWidth
        let base = BookshelfCoverGridLayout.resolve(
            viewportWidth: 393, appearance: appearance, isAccessibilitySize: false, booksPerRow: 3
        )
        let presentation = ShelfCoverTextMetrics.presentation(
            itemWidth: base.itemWidth, referenceWidth: base.itemWidth, size: typeSize,
            configuration: configuration, values: ShelfPreviewSample.regular.values
        )
        let scale = thumbWidth / max(1, base.itemWidth)
        let coverHeight = max(1, (base.itemHeight * scale).rounded())
        let textHeight = max(0, presentation.layout.infoHeight * scale)
        let bars = Self.bars(from: presentation, scale: scale)
        VStack(spacing: 2) {
            RoundedRectangle(cornerRadius: max(2, base.cornerRadius * scale), style: .continuous)
                .fill(LinearGradient(colors: [Color(red: 0.37, green: 0.49, blue: 0.47),
                                              Color(red: 0.20, green: 0.29, blue: 0.28)],
                                     startPoint: .topLeading, endPoint: .bottomTrailing))
                .frame(width: thumbWidth, height: coverHeight)
            ZStack(alignment: .topLeading) {
                ForEach(bars) { bar in
                    RoundedRectangle(cornerRadius: 1, style: .continuous)
                        .fill(Color(uiColor: bar.color).opacity(bar.opacity))
                        .frame(width: bar.width, height: bar.height)
                        .offset(x: bar.x, y: bar.y)
                }
            }
            .frame(width: thumbWidth, height: textHeight, alignment: .topLeading)
        }
        .frame(width: thumbWidth)
        .accessibilityHidden(true)
    }

    @MainActor
    private static func bars(from presentation: ShelfRowPresentation, scale: CGFloat) -> [Bar] {
        var result: [Bar] = []
        var nextID = 0
        for block in presentation.layout.blocks {
            let label = presentation.labels[block.id] ?? ShelfRowTextRenderer.attributedText(
                block.text, style: block.style, size: .large
            )
            let singleHeight = max(1, label.size().height)
            let measuredWidth = label.size().width
            let maxLines = block.field.supportsMaxLines ? max(1, min(3, block.style.maxLines)) : 1
            let lineCount = max(1, min(maxLines, Int((block.frame.height / singleHeight).rounded())))
            let lineHeight = max(singleHeight, block.frame.height / CGFloat(lineCount))
            let barHeight = max(1.6, min(3.4, CGFloat(block.style.fontSize) * scale * 0.34))
            for lineIndex in 0..<lineCount {
                let isLast = lineIndex == lineCount - 1
                let width = lineCount == 1 || isLast ? min(block.frame.width, measuredWidth) : block.frame.width
                let x: CGFloat
                switch block.alignment {
                case .left: x = block.frame.minX
                case .center: x = block.frame.minX + (block.frame.width - width) / 2
                case .right: x = block.frame.minX + block.frame.width - width
                }
                let lineTop = block.frame.minY + CGFloat(lineIndex) * lineHeight
                let y = lineTop + (lineHeight - barHeight / scale) / 2
                let strong = block.field == .title || block.style.isBold
                result.append(Bar(
                    id: nextID, x: x * scale, y: y * scale,
                    width: max(4, width * scale), height: barHeight,
                    color: ShelfRowTextRenderer.color(for: block.style),
                    opacity: strong ? 0.9 : 0.55
                ))
                nextID += 1
            }
        }
        return result
    }
}
