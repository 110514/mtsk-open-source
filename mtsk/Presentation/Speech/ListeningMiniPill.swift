//
//  ListeningMiniPill.swift
//  mtsk
//
//  听书统一 L3：朗读与有声书共用一个悬浮胶囊。
//  以前两个胶囊各写一套：尺寸（138×48 / 高 54）、拖动阈值（3 / 8）、吸附（左右 + 高度 / 只有左右）、
//  位置存档（两个键）都不同，朗读胶囊只显示「第 N 章」不显示书名。现在外观、拖动和位置存档只有一份，
//  两种会话只各自提供内容（`ListeningMiniPillContent`）。
//

import SwiftUI
import UIKit

/// 悬浮胶囊吸附的边。只存边 + 高度比例，实际坐标按当前容器和安全区算，分屏 / 旋转 / iPad 下不偏移。
enum ListeningPillEdge: String {
    case left
    case right
}

/// 胶囊显示的内容与操作：由朗读 / 有声书各自的宿主视图提供。
struct ListeningMiniPillContent {
    var bookTitle: String
    var chapterOrdinal: Int
    /// 真实章节标题（如「第349章 …」）。目录前面有版权页等条目时序号会比章号大，
    /// 胶囊优先显示标题与播放页一致；标题为空才退回序号。
    var chapterTitle: String = ""
    var sourceID: String
    var coverURL: String
    /// 与书架页同一张的本地封面文件（自定义/缓存），没有远程地址的本地书也靠它取图。
    var coverLocalPath: String? = nil
    var coverImage: UIImage?
    /// 封面占位图的书籍类型（有声书传 "audio"）。
    var coverSourceType: String?
    var isPlaying: Bool
    /// 正在取流 / 合成：圆钮显示转圈。
    var isLoading: Bool
    /// 本章进度 0...1，画在封面圆钮外圈。
    var chapterProgress: Double
    var onTogglePlayback: () -> Void
    var onOpenPlayer: () -> Void
    var onClose: () -> Void

    var displayTitle: String {
        let trimmed = bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? String(localized: "听书") : trimmed
    }

    var displayChapterLabel: String {
        displayChapterLabel(locale: .current)
    }

    func displayChapterLabel(locale: Locale) -> String {
        let trimmed = chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.isEmpty else { return trimmed }
        // 空标题回退走现有本地化格式，英文界面显示 Chapter N，不退回中文。
        let language = Bundle.preferredLocalizations(from: Bundle.main.localizations, forPreferences: [locale.identifier]).first
        let bundle = language.flatMap { Bundle.main.path(forResource: $0, ofType: "lproj") }.flatMap(Bundle.init(path:)) ?? .main
        return String(localized: "第 \(chapterOrdinal) 章", bundle: bundle, locale: locale)
    }
}

/// 胶囊位置的纯计算（可单测）：容器 + 安全区 + 吸附边 + 高度比例 → 左上角坐标。
struct ListeningPillPlacement: Equatable {
    static let size = CGSize(width: 204, height: 52)
    static let compactSize = CGSize(width: 52, height: 52)
    static let edgeMargin: CGFloat = 16
    static let topMargin: CGFloat = 8
    static let bottomMargin: CGFloat = 34
    /// 拖动起始阈值：两种胶囊以前是 3 和 8，取中间值，轻点不会被当成拖动。
    static let dragThreshold: CGFloat = 6
    static let defaultFraction: Double = 0.88
    /// 沿用朗读胶囊原来的存档键：老用户的朗读胶囊位置保留；有声书胶囊原来只存左右，改为跟随这份。
    static let edgeStorageKey = "com.mtsk.readaloud.pill_edge"
    static let fractionStorageKey = "com.mtsk.readaloud.pill_fraction"

    var container: CGSize
    var insets: EdgeInsets
    var isCompact = false

    var displayedSize: CGSize { isCompact ? Self.compactSize : Self.size }
    private var margin: CGFloat { isCompact ? 3 : Self.edgeMargin }
    var minX: CGFloat { insets.leading + margin }

    var topBound: CGFloat { insets.top + Self.topMargin }

    var usableHeight: CGFloat {
        max(container.height - topBound - insets.bottom - Self.bottomMargin - displayedSize.height, 1)
    }

    var maxX: CGFloat { max(container.width - displayedSize.width - insets.trailing - margin, minX) }

    func origin(edge: ListeningPillEdge, fraction: Double, drag: CGSize = .zero) -> CGPoint {
        let baseX = edge == .left ? minX : maxX
        let baseY = topBound + CGFloat(Self.clamp(fraction)) * usableHeight
        return CGPoint(
            x: min(max(baseX + drag.width, minX), maxX),
            y: min(max(baseY + drag.height, topBound), topBound + usableHeight)
        )
    }

    /// 松手：吸到较近的一边，并换算成新的高度比例。
    func snapped(edge: ListeningPillEdge, fraction: Double, translation: CGSize) -> (edge: ListeningPillEdge, fraction: Double) {
        let point = origin(edge: edge, fraction: fraction, drag: translation)
        let snapsLeft = point.x + displayedSize.width / 2 < container.width / 2
        let newFraction = Self.clamp(Double((point.y - topBound) / usableHeight))
        return (snapsLeft ? .left : .right, newFraction)
    }

    func shouldCollapse(edge: ListeningPillEdge, translation: CGSize) -> Bool {
        guard !isCompact, abs(translation.width) >= 24 else { return false }
        let destination = (edge == .left ? minX : maxX) + translation.width
        return destination < minX - 12 || destination > maxX + 12
    }

    private static func clamp(_ value: Double) -> Double {
        guard value.isFinite else { return defaultFraction }
        return min(max(value, 0), 1)
    }
}

/// 听书悬浮胶囊：封面圆钮（播放 / 暂停，外圈本章进度）· 书名 + 第 N 章（点按打开播放页）· 关闭（可撤销）。
struct ListeningMiniPill: View {
    let content: ListeningMiniPillContent
    var containerSize: CGSize
    var safeAreaInsets: EdgeInsets

    @AppStorage(ListeningPillPlacement.edgeStorageKey) private var pinnedEdgeRaw = ListeningPillEdge.left.rawValue
    @AppStorage(ListeningPillPlacement.fractionStorageKey) private var verticalFraction = ListeningPillPlacement.defaultFraction
    @AppStorage("com.mtsk.readaloud.pill_compact") private var isCompact = false

    @GestureState private var dragOffset: CGSize = .zero
    private var isDragging: Bool { dragOffset != .zero }

    private static let coverDiameter: CGFloat = 38
    // 盖在封面图上的遮罩和图标：底下是任意封面，与主题色无关。
    // swiftlint:disable:next theme_hardcoded_bw_color
    private static let coverScrim = Color.black.opacity(0.32)
    // swiftlint:disable:next theme_hardcoded_bw_color
    private static let coverGlyph = Color.white

    private var pinnedEdge: ListeningPillEdge {
        ListeningPillEdge(rawValue: pinnedEdgeRaw) ?? .left
    }

    private var placement: ListeningPillPlacement {
        ListeningPillPlacement(container: containerSize, insets: safeAreaInsets, isCompact: isCompact)
    }

    var body: some View {
        let origin = placement.origin(edge: pinnedEdge, fraction: verticalFraction, drag: dragOffset)
        HStack(spacing: AppSpacing.small) {
            coverButton
            if !isCompact {
                titleButton
                closeButton
            }
        }
        .padding(.leading, isCompact ? 0 : 4)
        .padding(.trailing, isCompact ? 0 : 2)
        .frame(width: placement.displayedSize.width, height: placement.displayedSize.height)
        .background(
            Capsule(style: .continuous)
                .fill(ReadingChromeStyle.background.opacity(0.96))
                .overlay(
                    Capsule(style: .continuous)
                        .stroke(ReadingChromeStyle.hairline, lineWidth: 0.5)
                )
                .shadow(
                    color: .black.opacity(isDragging ? 0.40 : 0.22),
                    radius: isDragging ? 12 : 7,
                    x: 0,
                    y: isDragging ? 5 : 2
                )
        )
        .contentShape(Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("listening.miniPill")
        .scaleEffect(isDragging ? 1.05 : 1.0)
        .animation(AppMotion.fast, value: isDragging)
        .offset(x: origin.x, y: origin.y)
        .simultaneousGesture(dragGesture)
    }

    private var dragGesture: some Gesture {
        DragGesture(minimumDistance: ListeningPillPlacement.dragThreshold)
            .updating($dragOffset) { value, state, _ in
                state = value.translation
            }
            .onEnded { value in
                let snapped = placement.snapped(edge: pinnedEdge, fraction: verticalFraction, translation: value.translation)
                let collapses = placement.shouldCollapse(edge: pinnedEdge, translation: value.translation)
                withAnimation(AppMotion.spring) {
                    pinnedEdgeRaw = snapped.edge.rawValue
                    verticalFraction = snapped.fraction
                    if collapses { isCompact = true }
                }
            }
    }

    private var coverButton: some View {
        Button {
            AppHaptics.light()
            if isCompact {
                withAnimation(AppMotion.spring) { isCompact = false }
            } else {
                content.onTogglePlayback()
            }
        } label: {
            ZStack {
                cover
                Circle().fill(Self.coverScrim)
                if isCompact {
                    Image(systemName: pinnedEdge == .left ? "chevron.right" : "chevron.left")
                        .appChromeFont(size: 14, weight: .bold)
                        .foregroundStyle(Self.coverGlyph)
                } else if content.isLoading && !content.isPlaying {
                    ProgressView()
                        .progressViewStyle(.circular)
                        .tint(Self.coverGlyph)
                        .scaleEffect(0.7)
                } else {
                    Image(systemName: content.isPlaying ? "pause.fill" : "play.fill")
                        .appChromeFont(size: 14, weight: .bold)
                        .foregroundStyle(Self.coverGlyph)
                }
            }
            .frame(width: Self.coverDiameter, height: Self.coverDiameter)
            .overlay(
                Circle()
                    .trim(from: 0, to: max(content.chapterProgress, 0.001))
                    .stroke(ReadingChromeStyle.accent, style: StrokeStyle(lineWidth: 2.5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                    .padding(-3)
                    .animation(AppMotion.standard, value: content.chapterProgress)
            )
            .frame(width: 44, height: 44)
            .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isCompact ? "展开听书悬浮窗" : (content.isPlaying ? "暂停听书" : "继续听书"))
        .accessibilityValue("本章 \(Int((content.chapterProgress * 100).rounded()))%")
        .accessibilityIdentifier(isCompact ? "listening.miniPill.expand" : "listening.miniPill.toggle")
    }

    @ViewBuilder
    private var cover: some View {
        if let image = content.coverImage {
            Image(uiImage: image)
                .resizable()
                .aspectRatio(contentMode: .fill)
                .frame(width: Self.coverDiameter, height: Self.coverDiameter)
                .clipShape(Circle())
        } else {
            AppBookCoverView(
                sourceID: content.sourceID,
                coverURL: content.coverURL,
                localPath: content.coverLocalPath,
                title: content.displayTitle,
                sourceType: content.coverSourceType,
                preset: .custom(width: Self.coverDiameter, height: Self.coverDiameter, cornerRadius: Self.coverDiameter / 2)
            )
            .frame(width: Self.coverDiameter, height: Self.coverDiameter)
            .clipShape(Circle())
        }
    }

    private var titleButton: some View {
        Button {
            AppHaptics.light()
            content.onOpenPlayer()
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text(content.displayTitle)
                    .appChromeFont(size: 13, weight: .semibold)
                    .foregroundStyle(ReadingChromeStyle.onChrome(0.92))
                    .lineLimit(1)
                Text(content.displayChapterLabel)
                    .appChromeFont(size: 11)
                    .monospacedDigit()
                    .foregroundStyle(ReadingChromeStyle.secondaryText)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("《\(content.displayTitle)》\(content.displayChapterLabel)")
        .accessibilityHint("打开听书播放页，拖向屏幕边缘可收起")
        .contextMenu {
            Button("收起听书悬浮窗", systemImage: "rectangle.compress.vertical") {
                withAnimation(AppMotion.spring) { isCompact = true }
            }
        }
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("listening.miniPill.open")
    }

    private var closeButton: some View {
        Button {
            AppHaptics.light()
            content.onClose()
        } label: {
            Image(systemName: "xmark")
                .appChromeFont(size: 12, weight: .bold)
                .foregroundStyle(ReadingChromeStyle.iconTint)
                .frame(width: 34, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("关闭听书")
        .accessibilityHint("几秒内可以撤销")
        .accessibilityIdentifier("listening.miniPill.close")
    }
}

/// 关闭胶囊后的撤销条：贴在底部，几秒后自动消失并真正停止听书。
struct ListeningMiniPillUndoBar: View {
    let pending: ListeningMiniPillDismissal.Pending
    let onUndo: () -> Void

    var body: some View {
        HStack(spacing: AppSpacing.compact) {
            Image(systemName: "headphones")
                .appChromeFont(size: 14, weight: .semibold)
                .foregroundStyle(ReadingChromeStyle.iconTint)
                .accessibilityHidden(true)
            Text(message)
                .appChromeFont(size: 14)
                .foregroundStyle(ReadingChromeStyle.onChrome(0.92))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)
            Button {
                AppHaptics.light()
                onUndo()
            } label: {
                Text("撤销")
                    .appChromeFont(size: 14, weight: .semibold)
                    .foregroundStyle(ReadingChromeStyle.accent)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("listening.miniPill.undo")
        }
        .padding(.leading, AppSpacing.large)
        .padding(.trailing, AppSpacing.small)
        .frame(maxWidth: 420)
        .frame(height: 48)
        .background(
            Capsule(style: .continuous)
                .fill(ReadingChromeStyle.background.opacity(0.97))
                .overlay(Capsule(style: .continuous).stroke(ReadingChromeStyle.hairline, lineWidth: 0.5))
                .shadow(color: .black.opacity(0.22), radius: 8, x: 0, y: 3)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("listening.miniPill.undoBar")
        .onAppear {
            UIAccessibility.post(notification: .announcement, argument: String(localized: "已关闭听书，可以撤销"))
        }
    }

    private var message: String {
        let title = pending.bookTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? String(localized: "已关闭听书") : String(localized: "已关闭《\(title)》")
    }
}
