import CoreGraphics
import Foundation
import UIKit

/// 已解析的栏内模块（`text == nil` 表示电池图标由渲染层绘制）。
struct ReaderPageBarResolvedModule: Equatable, Sendable {
    let kind: ReaderPageInfoModuleKind
    let text: String?
    /// 与前一个模块之间是否带进度分隔点「·」（仅相邻的进度数值模块）。
    let hasSeparatorBefore: Bool
}

/// 页眉 / 页脚统一栏布局求解器。
///
/// UIKit 分页页眉页脚与 SwiftUI 滚动/预览共用同一份结果，保证两种渲染层的
/// 压缩间距、缩字、标题省略与溢出隐藏规则一致：
/// 1. 单行标准间距；2. 单行压缩间距；3. 缩小字号（≥0.85 倍且 ≥9pt）；
/// 4. 书名/章节标题按栏宽比例省略截断；5. 仍溢出时从靠中缝一侧隐藏整项并上报。
enum ReaderPageBarLayoutSolver {
    static let standardItemSpacing: CGFloat = 6
    static let compressedItemSpacing: CGFloat = 3
    static let standardGroupGap: CGFloat = 12
    static let compressedGroupGap: CGFloat = 6
    static let minimumFontScale: CGFloat = 0.85
    static let minimumFontSize: CGFloat = 9
    static let titleWidthLimitRatio: CGFloat = 0.42
    static let batteryAspectRatio: CGFloat = 20.0 / 9.0
    static let scaleStep: CGFloat = 0.05

    private static let progressKinds: Set<ReaderPageInfoModuleKind> = [
        .chapterPage, .chapterProgress, .bookPage, .bookProgress
    ]

    struct Placed: Equatable, Sendable {
        /// nil 表示进度模块之间的分隔点「·」。
        let kind: ReaderPageInfoModuleKind?
        let text: String?
        /// 相对栏内容区原点（已扣除左右边距）的 frame。
        let frame: CGRect
    }

    struct Result: Equatable, Sendable {
        let leading: [Placed]
        let trailing: [Placed]
        /// 因宽度不足被隐藏的模块（按隐藏顺序；供编辑器预览提示）。
        let hidden: [ReaderPageInfoModuleKind]
        let font: UIFont
        let rowHeight: CGFloat
        let isEmpty: Bool
    }

    /// 解析一栏实际显示、并带好分隔标记的模块序列。
    static func resolve(
        leading: [ReaderPageInfoModuleKind],
        trailing: [ReaderPageInfoModuleKind],
        isChapterFirstPage: Bool,
        bookTitle: String,
        chapterTitle: String,
        chapterPageText: String,
        chapterProgressText: String,
        bookProgressText: String,
        bookPageText: String?,
        snapshot: ReaderPageInfoSnapshot,
        suppressesChapterTitleForHeading: Bool = false
    ) -> (leading: [ReaderPageBarResolvedModule], trailing: [ReaderPageBarResolvedModule]) {
        let visible = ReaderPageInfoModuleResolver.visibleKinds(
            leading: leading,
            trailing: trailing,
            isChapterFirstPage: isChapterFirstPage,
            hasBatteryLevel: snapshot.batteryLevel != nil,
            hasBookPage: bookPageText != nil,
            suppressesChapterTitleForHeading: suppressesChapterTitleForHeading
        )
        func build(_ kinds: [ReaderPageInfoModuleKind]) -> [ReaderPageBarResolvedModule] {
            var result: [ReaderPageBarResolvedModule] = []
            var previous: ReaderPageInfoModuleKind?
            for kind in kinds {
                let text: String?
                switch kind {
                case .batteryIcon:
                    text = nil
                case .batteryLevel:
                    guard let level = snapshot.batteryLevel else { continue }
                    text = ReaderPageInfoText.batteryLevel(level)
                case .chapterProgress:
                    text = chapterProgressText.isEmpty ? nil : chapterProgressText
                case .bookPage:
                    text = bookPageText
                case .bookProgress:
                    text = bookProgressText.isEmpty ? nil : bookProgressText
                case .chapterPage:
                    text = chapterPageText.isEmpty ? nil : chapterPageText
                case .time:
                    text = snapshot.clockText.isEmpty ? nil : snapshot.clockText
                case .bookTitle:
                    text = bookTitle.isEmpty ? nil : bookTitle
                case .chapterTitle:
                    text = chapterTitle.isEmpty ? nil : chapterTitle
                }
                guard text != nil || kind == .batteryIcon else { continue }
                let separator = previous.map { progressKinds.contains($0) && progressKinds.contains(kind) } ?? false
                result.append(ReaderPageBarResolvedModule(kind: kind, text: text, hasSeparatorBefore: separator))
                previous = kind
            }
            return result
        }
        return (build(visible.leading), build(visible.trailing))
    }

    /// 单行自适应排版。`availableWidth` 为栏内容区宽度（已扣除左右边距）。
    static func layout(
        leading: [ReaderPageBarResolvedModule],
        trailing: [ReaderPageBarResolvedModule],
        availableWidth: CGFloat,
        styleFontSize: CGFloat,
        styleFontWeight: Double
    ) -> Result {
        let width = max(0, availableWidth.isFinite ? availableWidth : 0)
        let baseSize = max(1, styleFontSize.isFinite ? styleFontSize : 12)
        let uiWeight = ReaderFontWeightResolver.uiFontWeight(for: styleFontWeight)
        let minScale = max(minimumFontScale, minimumFontSize / baseSize)

        let emptyFont = UIFont.systemFont(ofSize: baseSize, weight: uiWeight)
        let emptyRowHeight = max(ceil(emptyFont.lineHeight), 12)
        guard !leading.isEmpty || !trailing.isEmpty else {
            return Result(leading: [], trailing: [], hidden: [], font: emptyFont, rowHeight: emptyRowHeight, isEmpty: true)
        }

        struct Atom {
            let kind: ReaderPageInfoModuleKind?
            let text: String?
            let width: CGFloat
        }

        var leadingItems = leading
        var trailingItems = trailing
        let titleLimitWidth = floor(width * titleWidthLimitRatio)

        func measureText(_ text: String, font: UIFont, limit: CGFloat?) -> CGFloat {
            let raw = ceil((text as NSString).size(withAttributes: [.font: font]).width)
            if let limit { return min(raw, max(0, limit)) }
            return raw
        }
        func dotWidth(_ font: UIFont) -> CGFloat {
            ceil(("·" as NSString).size(withAttributes: [.font: font]).width)
        }
        func atoms(for items: [ReaderPageBarResolvedModule], font: UIFont, titleLimit: CGFloat?) -> [Atom] {
            var out: [Atom] = []
            for item in items {
                if item.hasSeparatorBefore {
                    out.append(Atom(kind: nil, text: "·", width: dotWidth(font)))
                }
                let w: CGFloat
                if item.kind == .batteryIcon {
                    w = ceil(font.pointSize * 1.6)
                } else {
                    let isTitle = item.kind == .bookTitle || item.kind == .chapterTitle
                    w = measureText(item.text ?? "", font: font, limit: isTitle ? titleLimit : nil)
                }
                out.append(Atom(kind: item.kind, text: item.text, width: w))
            }
            return out
        }
        func totalWidth(_ atoms: [Atom], spacing: CGFloat) -> CGFloat {
            guard !atoms.isEmpty else { return 0 }
            return atoms.reduce(0) { $0 + $1.width } + CGFloat(atoms.count - 1) * spacing
        }

        struct Attempt {
            let fits: Bool
            let font: UIFont
            let spacing: CGFloat
            let groupGap: CGFloat
            let leadingAtoms: [Atom]
            let trailingAtoms: [Atom]
            let leadingWidth: CGFloat
            let trailingWidth: CGFloat
        }
        func attempt(scale: CGFloat, compressed: Bool, titleLimit: CGFloat?) -> Attempt {
            let font = UIFont.systemFont(ofSize: baseSize * scale, weight: uiWeight)
            let spacing = compressed ? compressedItemSpacing : standardItemSpacing
            let groupGap = compressed ? compressedGroupGap : standardGroupGap
            let l = atoms(for: leadingItems, font: font, titleLimit: titleLimit)
            let t = atoms(for: trailingItems, font: font, titleLimit: titleLimit)
            let lw = totalWidth(l, spacing: spacing)
            let tw = totalWidth(t, spacing: spacing)
            let needed = lw + tw + ((!l.isEmpty && !t.isEmpty) ? groupGap : 0)
            return Attempt(
                fits: needed <= width + 0.5,
                font: font,
                spacing: spacing,
                groupGap: groupGap,
                leadingAtoms: l,
                trailingAtoms: t,
                leadingWidth: lw,
                trailingWidth: tw
            )
        }

        var scale: CGFloat = 1
        var chosen = attempt(scale: scale, compressed: false, titleLimit: nil)
        if !chosen.fits {
            chosen = attempt(scale: scale, compressed: true, titleLimit: nil)
        }
        if !chosen.fits {
            scale = max(minScale, 0.95)
            while true {
                chosen = attempt(scale: scale, compressed: true, titleLimit: nil)
                if chosen.fits || scale <= minScale + 0.001 { break }
                scale = max(minScale, scale - scaleStep)
            }
        }
        if !chosen.fits {
            chosen = attempt(scale: minScale, compressed: true, titleLimit: titleLimitWidth)
        }

        var hidden: [ReaderPageInfoModuleKind] = []
        var guardCount = 0
        while !chosen.fits && guardCount < 24 {
            guardCount += 1
            if chosen.trailingWidth >= chosen.leadingWidth, !trailingItems.isEmpty {
                hidden.append(trailingItems.removeFirst().kind)
            } else if !leadingItems.isEmpty {
                hidden.append(leadingItems.removeLast().kind)
            } else if !trailingItems.isEmpty {
                hidden.append(trailingItems.removeFirst().kind)
            } else {
                break
            }
            chosen = attempt(scale: minScale, compressed: true, titleLimit: titleLimitWidth)
        }

        let rowHeight = max(ceil(chosen.font.lineHeight), 12)

        func place(_ atoms: [Atom], endAligned: Bool) -> [Placed] {
            let total = totalWidth(atoms, spacing: chosen.spacing)
            var cursor = endAligned ? max(0, width - total) : 0
            let textY = (rowHeight - chosen.font.lineHeight) / 2
            var placed: [Placed] = []
            for (index, atom) in atoms.enumerated() {
                if index > 0 { cursor += chosen.spacing }
                if atom.kind == .batteryIcon {
                    let bw = atom.width
                    let bh = bw / batteryAspectRatio
                    placed.append(Placed(
                        kind: atom.kind,
                        text: atom.text,
                        frame: CGRect(x: cursor, y: (rowHeight - bh) / 2, width: bw, height: bh)
                    ))
                } else {
                    placed.append(Placed(
                        kind: atom.kind,
                        text: atom.text,
                        frame: CGRect(x: cursor, y: textY, width: atom.width, height: ceil(chosen.font.lineHeight))
                    ))
                }
                cursor += atom.width
            }
            return placed
        }

        return Result(
            leading: place(chosen.leadingAtoms, endAligned: false),
            trailing: place(chosen.trailingAtoms, endAligned: true),
            hidden: hidden,
            font: chosen.font,
            rowHeight: rowHeight,
            isEmpty: false
        )
    }

    /// 空栏结果（无模块或当前页全部隐藏）。
    static func empty(fontSize: CGFloat, fontWeight: Double) -> Result {
        let font = UIFont.systemFont(
            ofSize: max(1, fontSize.isFinite ? fontSize : 12),
            weight: ReaderFontWeightResolver.uiFontWeight(for: fontWeight)
        )
        return Result(
            leading: [],
            trailing: [],
            hidden: [],
            font: font,
            rowHeight: max(ceil(font.lineHeight), 12),
            isEmpty: true
        )
    }

    /// 分隔点与纯数值模块使用等宽数字；标题文字模块不强制等宽。
    static func usesMonospacedDigits(_ kind: ReaderPageInfoModuleKind?) -> Bool {
        guard let kind else { return true }
        switch kind {
        case .time, .batteryLevel, .chapterPage, .chapterProgress, .bookPage, .bookProgress:
            return true
        default:
            return false
        }
    }
}

/// 页眉 / 页脚栏的真实占位高度。
///
/// 与 `ReaderPageBarLayoutSolver` 共用同一套排版结果：按槽位里实际存在的模块与样式求出
/// 绘制所需行高，再按与 `ReaderPageFooterStyle.singleLineHeight` 相同的口径加上下内边距
/// （行高 + 4pt，最低 18pt）。栏内没有任何可显示模块时返回 0（不占位）。
enum ReaderPageBarMetrics {
    static let verticalPadding: CGFloat = 4
    static let minimumHeight: CGFloat = 18

    /// 保守样本文案：取较长文本，保证预留高度不小于真实内容。
    static func sampleText(for kind: ReaderPageInfoModuleKind) -> String {
        switch kind {
        case .bookTitle: return "红笺旧事"
        case .chapterTitle: return "第七章 山雨欲来"
        case .time: return "23:59"
        case .batteryIcon: return ""
        case .batteryLevel: return "100%"
        case .chapterPage: return "9999/9999"
        case .chapterProgress: return "99.9%"
        case .bookPage: return "9999/9999"
        case .bookProgress: return "99.9%"
        }
    }

    /// 一栏在所有页面状态（章首页 / 非章首页）下所需的最大真实高度。
    static func height(
        leading: [ReaderPageInfoModuleKind],
        trailing: [ReaderPageInfoModuleKind],
        availableWidth: CGFloat,
        fontSize: CGFloat,
        fontWeight: Double
    ) -> CGFloat {
        guard !leading.isEmpty || !trailing.isEmpty else { return 0 }
        let snapshot = ReaderPageInfoSnapshot(clockText: sampleText(for: .time), batteryLevel: 1)
        var rowHeights: [CGFloat] = []
        for isChapterFirstPage in [true, false] {
            let resolved = ReaderPageBarLayoutSolver.resolve(
                leading: leading,
                trailing: trailing,
                isChapterFirstPage: isChapterFirstPage,
                bookTitle: sampleText(for: .bookTitle),
                chapterTitle: sampleText(for: .chapterTitle),
                chapterPageText: sampleText(for: .chapterPage),
                chapterProgressText: sampleText(for: .chapterProgress),
                bookProgressText: sampleText(for: .bookProgress),
                bookPageText: sampleText(for: .bookPage),
                snapshot: snapshot
            )
            guard !resolved.leading.isEmpty || !resolved.trailing.isEmpty else { continue }
            let result = ReaderPageBarLayoutSolver.layout(
                leading: resolved.leading,
                trailing: resolved.trailing,
                availableWidth: availableWidth,
                styleFontSize: fontSize,
                styleFontWeight: fontWeight
            )
            guard !result.isEmpty else { continue }
            rowHeights.append(result.rowHeight)
        }
        guard let maxRowHeight = rowHeights.max() else { return 0 }
        return max(minimumHeight, maxRowHeight + verticalPadding)
    }
}

/// UIKit 侧通用模块栏视图：按求解器结果绘制文字 / 分隔点 / 电池图标。
/// 页眉与页脚各持有一个实例（挂在 `MTSKReadPageViewController` 上）。
final class ReaderPageBarUIKitView: UIView {
    private var renderedSignature: [String] = []

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(
        result: ReaderPageBarLayoutSolver.Result,
        textColor: UIColor,
        batteryLevel: Float?,
        accessibilityTitleIdentifier: Bool,
        accessibilityProgressIdentifier: Bool
    ) {
        guard !result.isEmpty else {
            subviews.forEach { $0.removeFromSuperview() }
            renderedSignature = ["empty"]
            return
        }
        var signature: [String] = [
            textColor.description,
            String(format: "%.2f", result.font.pointSize),
            String(format: "%.2f", result.rowHeight),
            String(format: "%.2f", bounds.height)
        ]
        for (index, placed) in (result.leading + result.trailing).enumerated() {
            let batteryText = placed.kind == .batteryIcon
                ? (batteryLevel.map { String(format: "%.2f", $0) } ?? "nil")
                : ""
            signature.append(
                "\(index)|\(placed.kind?.rawValue ?? "dot")|\(placed.text ?? "")|"
                + "\(Int(placed.frame.minX.rounded()))|\(Int(placed.frame.minY.rounded()))|"
                + "\(Int(placed.frame.width.rounded()))|\(Int(placed.frame.height.rounded()))|\(batteryText)"
            )
        }
        guard signature != renderedSignature else { return }
        renderedSignature = signature
        subviews.forEach { $0.removeFromSuperview() }

        // 栏视图高度按真实栏高预留（含上下内边距）；内容按行高在栏内垂直居中。
        let verticalInset = max(0, (bounds.height - result.rowHeight) / 2)
        for placed in result.leading + result.trailing {
            let frame = placed.frame.offsetBy(dx: 0, dy: verticalInset)
            if placed.kind == .batteryIcon {
                guard let level = batteryLevel else { continue }
                let indicator = MTSKBatteryIndicatorView()
                indicator.level = max(0, min(1, level))
                indicator.tint = textColor
                indicator.targetSize = frame.size
                indicator.frame = frame
                addSubview(indicator)
            } else if let text = placed.text {
                let label = UILabel()
                label.font = result.font
                label.textColor = placed.kind == nil ? textColor.withAlphaComponent(0.55) : textColor
                label.text = text
                label.lineBreakMode = .byTruncatingTail
                label.frame = frame
                if accessibilityTitleIdentifier, placed.kind == .chapterTitle {
                    label.accessibilityIdentifier = "reader.page.title"
                }
                if accessibilityProgressIdentifier,
                   placed.kind == .chapterPage || placed.kind == .bookProgress {
                    label.accessibilityIdentifier = "reader.progress"
                }
                addSubview(label)
            }
        }
    }
}
