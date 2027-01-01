import SwiftUI

/// 在线阅读器和本地阅读器共用的顶栏外壳。
///
/// 只负责标题、返回、书签、更多等通用动作；目录、设置、听书等业务内容仍由各自页面提供。
/// 纸墨/经典两套视觉在这里统一切换，避免本地阅读器再维护一份顶栏图标。
struct ReaderTopBar: View {
    enum Style {
        case ink
        case classic
    }

    let style: Style
    let bookTitle: String
    var chapterTitle: String = ""
    let isBookmarked: Bool
    var showsBookmark: Bool = true
    /// 「更多」面板没有内容时（本地漫画）连入口一起收起。
    var showsMore: Bool = true
    var isBookmarkDisabled: Bool = false
    /// 标题无障碍值，与展示用的 chapterTitle 分开：在线阅读器展示繁简转换后的标题，
    /// 但 value 一直用未转换的章节名，UI 测试按这个值断言章节。
    var chapterAccessibilityValue: String? = nil
    var horizontalInsets: EdgeInsets = EdgeInsets(top: 0, leading: 0, bottom: 0, trailing: 0)
    var titleAccessibilityIdentifier: String = "reader.chapter.title"
    var backAccessibilityIdentifier: String = "reader.back.button"
    var bookmarkAccessibilityIdentifier: String = "reader.toolbar.bookmark"
    var moreAccessibilityIdentifier: String = "reader.toolbar.more"
    var moreAccessibilityLabel: String = "更多"
    /// 本地原书排版需要把「查看图片」等入口塞进顶栏；在线阅读器传 nil。
    var trailingAccessory: AnyView? = nil
    let onBack: () -> Void
    let onBookmark: () -> Void
    let onMore: () -> Void

    private static let inkIconSpacing: CGFloat = 2

    @ViewBuilder
    var body: some View {
        switch style {
        case .ink:
            inkBody
        case .classic:
            classicBody
        }
    }

    private var inkBody: some View {
        AppBarSlots(
            leading: inkIconButton(
                systemImage: "chevron.backward",
                accessibilityLabel: "返回",
                accessibilityIdentifier: backAccessibilityIdentifier,
                action: onBack
            )
            .padding(.leading, horizontalInsets.leading),
            center: VStack(spacing: 1) {
                Text(bookTitle)
                    .appChromeFont(size: 15.5, weight: .semibold)
                    .foregroundStyle(InkReader.text)
                    .lineLimit(1)
                if !chapterTitle.isEmpty {
                    Text(chapterTitle)
                        .appChromeFont(size: 11)
                        .foregroundStyle(InkReader.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(bookTitle)
            .accessibilityIdentifier(titleAccessibilityIdentifier)
            .accessibilityValue(chapterAccessibilityValue ?? chapterTitle),
            trailing: HStack(spacing: Self.inkIconSpacing) {
                accessoryAndBookmark
                if showsMore {
                    inkIconButton(
                        systemImage: "ellipsis",
                        accessibilityLabel: moreAccessibilityLabel,
                        accessibilityIdentifier: moreAccessibilityIdentifier,
                        action: onMore
                    )
                }
            }
            .padding(.trailing, horizontalInsets.trailing),
            gap: AppSpacing.xSmall,
            minimumSymmetricCenterWidth: 144
        )
        .padding(.horizontal, 6)
        .frame(height: ReadingChromeStyle.topBarHeight)
    }

    private var classicBody: some View {
        HStack(spacing: 0) {
            classicIconButton(
                assetName: "target_back",
                highlightedAssetName: "target_back_hl",
                accessibilityLabel: "返回",
                accessibilityIdentifier: backAccessibilityIdentifier,
                action: onBack
            )
            Text(bookTitle)
                .appChromeFont(size: 17)
                .foregroundStyle(ReadingChromeStyle.iconTint)
                .lineLimit(1)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier(titleAccessibilityIdentifier)
                .accessibilityValue(chapterAccessibilityValue ?? chapterTitle)
            accessoryAndBookmark
            if showsMore {
                classicIconButton(
                    assetName: "target_more",
                    highlightedAssetName: "target_more_hl",
                    accessibilityLabel: moreAccessibilityLabel,
                    accessibilityIdentifier: moreAccessibilityIdentifier,
                    action: onMore
                )
            }
        }
        .padding(.horizontal, 6)
        .padding(.leading, horizontalInsets.leading)
        .padding(.trailing, horizontalInsets.trailing)
        .frame(height: ReadingChromeStyle.topBarHeight)
    }

    @ViewBuilder
    private var accessoryAndBookmark: some View {
        if let trailingAccessory {
            trailingAccessory
        }
        if showsBookmark {
            ReaderTopBarBookmarkButton(
                isBookmarked: isBookmarked,
                accessibilityLabel: bookmarkAccessibilityLabel,
                action: onBookmark
            )
            .accessibilityIdentifier(bookmarkAccessibilityIdentifier)
            .disabled(isBookmarkDisabled)
        }
    }

    private var bookmarkAccessibilityLabel: String {
        isBookmarked ? "取消书签" : "添加书签"
    }

    private func inkIconButton(
        systemImage: String,
        accessibilityLabel: String,
        accessibilityIdentifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            AppHaptics.light()
            action()
        } label: {
            Image(systemName: systemImage)
                .appChromeFont(size: 17, weight: .medium)
                .foregroundStyle(InkReader.text.opacity(0.88))
                .appControlTarget()
        }
        .buttonStyle(InkReaderPressStyle())
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    private func classicIconButton(
        assetName: String,
        highlightedAssetName: String,
        accessibilityLabel: String,
        accessibilityIdentifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(assetName)
                .resizable()
                .scaledToFit()
                .frame(width: 34, height: 34)
                .frame(width: 44, height: ReadingChromeStyle.topBarHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(ReaderAssetButtonStyle(highlightedAssetName: highlightedAssetName, imageSize: 34))
        .accessibilityLabel(accessibilityLabel)
        .accessibilityIdentifier(accessibilityIdentifier)
    }
}
