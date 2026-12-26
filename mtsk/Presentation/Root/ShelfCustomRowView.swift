import SwiftUI
import UIKit

@MainActor
enum ShelfRowTextRenderer {
    static var secondaryUIColor: UIColor { AppSkinPalette.active.ui(.secondaryLabelText) }

    static func color(for style: ShelfFieldStyle) -> UIColor {
        switch style.color {
        case .primary: return AppSkinPalette.active.ui(.labelText)
        case .secondary: return secondaryUIColor
        case .accent: return ShelfCustomizationTheme.accentUIColor
        case .custom:
            return ShelfCustomizationTheme.customUIColor(hex: style.customColorHex) ?? secondaryUIColor
        }
    }

    static func availableFontName(_ name: String) -> String {
        guard !name.isEmpty else { return "" }
        let library = ReaderAppearanceLibrary.shared
        let isImported = library.fonts.contains { $0.postScriptName == name }
        if isImported, let gate = PremiumGate.current, !gate.allows(.customFonts) { return "" }
        return UIFont(name: name, size: 15) == nil ? "" : name
    }

    static func attributedText(_ text: String, style: ShelfFieldStyle, size: DynamicTypeSize) -> NSAttributedString {
        let points = AppScaledFont.scaledSize(CGFloat(style.fontSize), dynamicTypeSize: size, cap: AppScaledFont.contentCap)
        let resolved = ReaderFontWeightResolver.resolvedFont(
            name: availableFontName(style.fontName), size: points, weight: style.resolvedWeightValue
        )
        var attributes: [NSAttributedString.Key: Any] = [
            .font: resolved.font, .foregroundColor: color(for: style)
        ]
        if let stroke = resolved.syntheticStrokeWidth { attributes[.strokeWidth] = stroke }
        if style.isItalic {
            let descriptor = resolved.font.fontDescriptor
            if let italic = descriptor.withSymbolicTraits(descriptor.symbolicTraits.union(.traitItalic)) {
                attributes[.font] = UIFont(descriptor: italic, size: points)
            } else {
                attributes[.obliqueness] = 0.18
            }
        }
        return NSAttributedString(string: text, attributes: attributes)
    }
}

/// 一次生成行高、位置和绘制字符串，原生左滑容器与行内容共用该结果。
struct ShelfRowPresentation {
    let layout: ShelfRowLayoutResult
    let labels: [ShelfCustomField: NSAttributedString]
    var rowHeight: CGFloat { layout.rowHeight }
    var isExpanded: Bool { layout.isExpanded }
    var contentWidth: CGFloat { ShelfCustomRowMetrics.rowContentWidth(infoWidth: layout.infoWidth) }
}

enum ShelfCustomRowMetrics {
    static let coverWidth: CGFloat = 60
    static let coverHeight: CGFloat = ShelfRowLayoutResult.baseInfoHeight
    static let coverTextSpacing: CGFloat = 16
    static let horizontalInset: CGFloat = 16
    // 与 BookshelfSelectionButton 的列表勾选区等宽。
    static let selectionMarkWidth = AppSpacing.extraLarge

    private static func columnCount(_ width: CGFloat, size: DynamicTypeSize) -> Int {
        let minimum = AppWideLayout.feedColumnWidth(for: size, standard: 360)
        return max(1, Int(width / minimum))
    }

    static func columns(for width: CGFloat, size: DynamicTypeSize) -> [GridItem] {
        let item = GridItem(.flexible(minimum: 0), spacing: 0, alignment: .top)
        return Array(repeating: item, count: columnCount(width, size: size))
    }

    static func columnWidth(_ width: CGFloat, size: DynamicTypeSize) -> CGFloat {
        width / CGFloat(columnCount(width, size: size))
    }

    static func infoWidth(viewportWidth: CGFloat, editing: Bool, size: DynamicTypeSize) -> CGFloat {
        let selection = editing ? selectionMarkWidth + AppSpacing.standard : 0
        let available = columnWidth(viewportWidth, size: size) - selection - 2 * horizontalInset
        return max(1, available - coverWidth - coverTextSpacing)
    }

    static func rowContentWidth(infoWidth: CGFloat) -> CGFloat {
        2 * horizontalInset + coverWidth + coverTextSpacing + infoWidth
    }

    @MainActor
    static func presentation(
        viewportWidth: CGFloat, editing: Bool = false, size: DynamicTypeSize,
        configuration: BookshelfRowCustomizationConfiguration, values: ShelfCustomRowValues
    ) -> ShelfRowPresentation {
        var labels: [ShelfCustomField: NSAttributedString] = [:]
        let layout = ShelfRowLayoutEngine.layout(
            configuration: configuration, values: values,
            canvasWidth: infoWidth(viewportWidth: viewportWidth, editing: editing, size: size)
        ) { field, text, style in
            let label = ShelfRowTextRenderer.attributedText(text, style: style, size: size)
            assert(labels[field] == nil)
            labels[field] = label
            return label.size()
        }
        return ShelfRowPresentation(layout: layout, labels: labels)
    }
}

/// 书封文字区度量：块宽 = 网格单格宽度；字段字号、行距、分隔随块宽相对 3 列基准自适应缩放，
/// 下限 0.90×（保证每行 4–5 本时文字仍清晰可读），上限 1.75×；放不下的内容省略截断。
enum ShelfCoverTextMetrics {
    static let scaleRange: ClosedRange<CGFloat> = 0.9...1.75

    static func scale(itemWidth: CGFloat, referenceWidth: CGFloat) -> CGFloat {
        guard itemWidth > 0, referenceWidth > 0 else { return 1 }
        return min(max(itemWidth / referenceWidth, scaleRange.lowerBound), scaleRange.upperBound)
    }

    /// 3 列基准块宽：字段字号、行距与分隔按块宽相对它缩放（0.90×–1.75×），
    /// 真实书架卡片与编辑器预览共用同一基准。
    static func referenceWidth(viewportWidth: CGFloat, appearance: ShelfCoverAppearanceKind,
                               size: DynamicTypeSize) -> CGFloat {
        BookshelfCoverGridLayout.resolve(
            viewportWidth: viewportWidth, appearance: appearance,
            isAccessibilitySize: size.isAccessibilitySize, booksPerRow: 3
        ).itemWidth
    }

    /// 自动按 3 列基准取基准块宽的书封文字区排版。
    @MainActor
    static func presentation(
        viewportWidth: CGFloat, appearance: ShelfCoverAppearanceKind, itemWidth: CGFloat,
        size: DynamicTypeSize, configuration: BookshelfRowCustomizationConfiguration, values: ShelfCustomRowValues
    ) -> ShelfRowPresentation {
        presentation(
            itemWidth: itemWidth,
            referenceWidth: referenceWidth(viewportWidth: viewportWidth, appearance: appearance, size: size),
            size: size, configuration: configuration, values: values
        )
    }

    @MainActor
    static func presentation(
        itemWidth: CGFloat, referenceWidth: CGFloat, size: DynamicTypeSize,
        configuration: BookshelfRowCustomizationConfiguration, values: ShelfCustomRowValues
    ) -> ShelfRowPresentation {
        var labels: [ShelfCustomField: NSAttributedString] = [:]
        let scale = self.scale(itemWidth: itemWidth, referenceWidth: referenceWidth)
        let options = ShelfTextLayoutOptions.cover(scale: scale)
        let layout = ShelfRowLayoutEngine.layout(
            configuration: configuration, values: values, canvasWidth: itemWidth, options: options,
            measureHeight: { field, text, style, maxWidth in
                let label = ShelfRowTextRenderer.attributedText(text, style: style, size: size)
                let singleHeight = ceil(label.size().height)
                let rect = label.boundingRect(
                    with: CGSize(width: max(1, maxWidth), height: .greatestFiniteMagnitude),
                    options: [.usesLineFragmentOrigin, .usesFontLeading], context: nil
                )
                let limit = singleHeight * CGFloat(max(1, min(ShelfFieldStyle.maxLinesRange.upperBound, style.maxLines)))
                return min(ceil(rect.height), limit)
            }
        ) { field, text, style in
            let label = ShelfRowTextRenderer.attributedText(text, style: style, size: size)
            labels[field] = label
            return label.size()
        }
        return ShelfRowPresentation(layout: layout, labels: labels)
    }
}

extension ShelfCustomRowValues {
    init(online item: BookshelfItemViewData, sourceType: String?) {
        let name = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(
            title: name.isEmpty ? String(localized: "未命名书籍") : name,
            author: item.author,
            readingPosition: item.progressText,
            percentage: item.storedWholeBookProgress ?? item.comicReadFraction,
            latestChapter: item.latestCachedChapterTitle ?? item.cachedChapters?.last?.title ?? "",
            unreadCount: item.unreadChapterCount,
            updateStatus: item.isUpdatePaused ? String(localized: "停更") : String(localized: "更新中"),
            bookType: BookSourceKind(stringValue: sourceType).displayName
        )
    }

    init(local book: LocalBook) {
        let name = book.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let position: String
        if book.lastReadAt == nil {
            position = String(localized: "未开始阅读")
        } else if book.format == .pdf {
            position = String(localized: "第 \(book.chapterIndex + 1) 页")
        } else if book.chapters.indices.contains(book.chapterIndex) {
            position = book.chapters[book.chapterIndex].title
        } else {
            position = String(localized: "继续阅读")
        }
        self.init(
            title: name.isEmpty ? String(localized: "未命名书籍") : name,
            author: book.author, readingPosition: position, percentage: book.storedWholeBookProgress,
            latestChapter: book.format == .pdf ? "" : book.chapters.last?.title ?? "",
            bookType: book.format.rawValue.uppercased()
        )
    }
}

/// 字段块渲染（定位、分隔圆点、点选高亮与无障碍），列表行与书封卡片共用。
struct ShelfRowFieldsView: View {
    let presentation: ShelfRowPresentation
    var highlightedField: ShelfCustomField? = nil
    var selectField: ((ShelfCustomField) -> Void)? = nil
    var accessibilityPrefix: String = "bookshelf.customization.preview"

    var body: some View {
        let layout = presentation.layout
        ZStack(alignment: .topLeading) {
            Color.clear
            ForEach(layout.blocks) { block in
                if let label = presentation.labels[block.id] {
                    fieldView(block, label: label)
                        .position(x: block.frame.midX, y: block.frame.midY)
                }
            }
            ForEach(layout.separators.indices, id: \.self) { index in
                let rect = layout.separators[index]
                Text("·")
                    .font(.system(size: layout.separatorFontSize, weight: .semibold))
                    .foregroundStyle(ShelfCustomizationTheme.secondaryText)
                    .frame(width: rect.width, height: rect.height)
                    .clipped()
                    .position(x: rect.midX, y: rect.midY)
                    .accessibilityHidden(true)
            }
        }
        .frame(width: layout.infoWidth, height: layout.infoHeight, alignment: .topLeading)
    }

    @ViewBuilder
    private func fieldView(_ block: ShelfRowBlockFrame, label: NSAttributedString) -> some View {
        let text = ShelfRowLabel(value: label, maxLines: block.style.maxLines,
                                 alignment: textAlignment(for: block.alignment))
            .frame(width: block.frame.width, height: block.frame.height)
            .clipped()
        if let selectField {
            Button { selectField(block.id) } label: {
                text.background {
                    if highlightedField == block.id {
                        // 边框画在块内部，避免居中描边被块边界或外层容器裁掉一半。
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(ShelfCustomizationTheme.accent.opacity(0.13))
                            .overlay {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(ShelfCustomizationTheme.accent, lineWidth: 1)
                            }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(block.id.title)
            .accessibilityValue(block.text)
            .accessibilityIdentifier("\(accessibilityPrefix).\(block.id.rawValue)")
        } else {
            text.accessibilityLabel(block.text)
        }
    }

    private func textAlignment(for alignment: ShelfFieldAlignment) -> NSTextAlignment {
        switch alignment {
        case .left: return .left
        case .center: return .center
        case .right: return .right
        }
    }
}

struct ShelfCustomListRow<Cover: View>: View {
    let presentation: ShelfRowPresentation
    var highlightedField: ShelfCustomField? = nil
    var selectField: ((ShelfCustomField) -> Void)? = nil
    @ViewBuilder let cover: () -> Cover

    var body: some View {
        if presentation.isExpanded {
            // 极端排版下整行比屏幕宽，横向滚动查看全部字段；行高与普通行一致。
            ScrollView(.horizontal, showsIndicators: true) {
                rowCore
                    .frame(width: presentation.contentWidth, alignment: .leading)
                    .contentShape(Rectangle())
            }
            .frame(maxWidth: .infinity)
            .frame(height: presentation.rowHeight)
        } else {
            rowCore
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
        }
    }

    private var rowCore: some View {
        HStack(alignment: .top, spacing: ShelfCustomRowMetrics.coverTextSpacing) {
            cover().frame(width: ShelfCustomRowMetrics.coverWidth, height: ShelfCustomRowMetrics.coverHeight)
            ShelfRowFieldsView(presentation: presentation, highlightedField: highlightedField,
                               selectField: selectField)
        }
        .padding(.horizontal, ShelfCustomRowMetrics.horizontalInset)
        .padding(.vertical, ShelfRowLayoutResult.verticalInset)
    }
}

/// UILabel 与测量共用同一串属性，保留单字形字体的合成字重和斜体；
/// 书封书名字段可设最多 1–3 行，超出部分尾部省略。
private struct ShelfRowLabel: UIViewRepresentable {
    let value: NSAttributedString
    var maxLines: Int = 1
    var alignment: NSTextAlignment = .left

    func makeUIView(context: Context) -> UILabel {
        let label = UILabel()
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        label.lineBreakMode = .byTruncatingTail
        label.isUserInteractionEnabled = false
        apply(to: label)
        return label
    }

    func updateUIView(_ label: UILabel, context: Context) {
        label.attributedText = value
        apply(to: label)
    }

    private func apply(to label: UILabel) {
        label.numberOfLines = max(1, min(ShelfFieldStyle.maxLinesRange.upperBound, maxLines))
        label.textAlignment = alignment
        label.lineBreakMode = .byTruncatingTail
    }
}
