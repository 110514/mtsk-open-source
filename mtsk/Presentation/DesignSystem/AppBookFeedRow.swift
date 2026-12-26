//
//  AppBookFeedRow.swift
//  mtsk
//
//  Unified book feed row used across Search results and Discover feeds.
//

import SwiftUI

/// 书籍列表保持懒加载。窄分屏和辅助字号使用单列，其他宽度由网格按实际提议宽度排版。
struct AppBookFeedGrid<Content: View>: View {
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.windowMetrics) private var window
    @ViewBuilder let content: () -> Content

    var body: some View {
        let minimum = AppWideLayout.feedColumnWidth(for: typeSize)
        let sizing: GridItem.Size = window.width < minimum * 2
            ? .flexible(minimum: 0)
            : .adaptive(minimum: minimum)
        LazyVGrid(columns: [GridItem(sizing, spacing: 0, alignment: .top)], spacing: 0) {
            content()
        }
        .appReadableWidth(AppWideLayout.feedWidth)
    }
}

struct AppBookFeedRow: View {
    @Environment(\.dynamicTypeSize) private var typeSize

    static let dividerLeadingInset: CGFloat = AppSpacing.standard + AppBookCoverPreset.feedRow.size.width + AppSpacing.compact

    let item: SearchBookItem
    var showsSourceName: Bool = false
    var isInBookshelf: Bool = false
    var showsDescription: Bool = true
    var loadsCover: Bool = true
    var showsOriginCount: Bool = true

    var body: some View {
        HStack(alignment: .top, spacing: AppSpacing.compact) {
            AppBookCoverView(
                sourceID: item.sourceID,
                coverURL: loadsCover ? item.cover : nil,
                title: item.bookName,
                sourceType: item.sourceType,
                preset: .feedRow
            )

            VStack(alignment: .leading, spacing: 5) {
                Text(item.bookName)
                    .modifier(FeedRowTitleFont())
                    .foregroundStyle(InkPaper.primaryStyle)
                    .multilineTextAlignment(.leading)
                    .modifier(AppTitleSafeRange(
                        text: item.bookName,
                        designSize: AppBookFeedRowAppearanceKind.active.usesDengxiaTitleStyle ? 17 : 16.5,
                        weight: .semibold,
                        preferredLines: 2,
                        scaleFloor: typeSize.isAccessibilitySize ? 1 : 0.85
                    ))

                if isInBookshelf || showsSourceName || (showsOriginCount && item.originCount > 1) {
                    HStack(spacing: AppSpacing.small) {
                        if isInBookshelf {
                            shelfBadge.fixedSize()
                        }
                        if showsSourceName {
                            badgePill(text: item.sourceName)
                        }
                        if showsOriginCount, item.originCount > 1 {
                            badgePill(text: String(localized: "来自 \(item.originCount) 个源"))
                        }
                    }
                }

                if let meta = metadataText {
                    Text(meta)
                        .appFont(size: 13)
                        .foregroundStyle(InkPaper.secondaryStyle)
                        .lineLimit(typeSize >= .xxLarge ? 2 : 1)
                }

                if showsDescription,
                   let desc = normalizedDescription {
                    Text(desc)
                        .appFont(size: 12.5)
                        .foregroundStyle(AppBookFeedRowAppearanceKind.active.descriptionColor)
                        .lineLimit(2)
                        .lineSpacing(2)
                }

                if let chapterText {
                    Text(chapterText)
                        .appFont(size: 12.5)
                        .foregroundStyle(AppBookFeedRowAppearanceKind.active.chapterColor)
                        .lineLimit(typeSize >= .xxLarge ? 2 : 1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, AppSpacing.standard)
        .padding(.vertical, 10)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    @ViewBuilder
    private var shelfBadge: some View {
        switch AppBookFeedRowAppearanceKind.active {
        case .dengxia:
            Text("在书架")
                .appFont(size: 11)
                .foregroundStyle(InkPaper.accent)
        case .ink:
            Text("在书架")
                .appFont(size: 11, weight: .semibold)
                .foregroundStyle(InkPaper.accent)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(Capsule(style: .continuous).fill(InkPaper.accentSoft))
        case .classic:
            Text("在书架")
                .appFont(size: 11, weight: .medium)
                .foregroundStyle(.white)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .background(AppPalette.selectionAccent)
                .clipShape(Capsule())
        }
    }

    @ViewBuilder
    private func badgePill(text: String) -> some View {
        if AppBookFeedRowAppearanceKind.active.usesOutlinedBadges {
            // 新版：细描边标签，不抢标题的视线。
            Text(text)
                .appFont(size: 11, weight: .medium)
                .foregroundStyle(InkPaper.inkSecondary)
                .lineLimit(1)
                .padding(.horizontal, 7)
                .padding(.vertical, 2)
                .overlay(Capsule(style: .continuous).stroke(InkPaper.outline, lineWidth: 0.75))
        } else {
            classicBadgePill(text: text)
        }
    }

    private func classicBadgePill(text: String) -> some View {
        Text(text)
            .appFont(size: 11, weight: .medium)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Color(.systemGray5))
            .clipShape(Capsule())
    }

    private var metadataText: String? {
        var parts: [String] = []
        // 这一行是「作者 · 分类 · 状态 · 字数」，书源可能把多个值用换行拼进同一个字段，
        // 不折叠的话渲染会停在第一个换行处，后面的分类和状态就看不见了。
        if let author = item.author?.nonEmptySingleLine {
            parts.append(author)
        }
        if let category = item.category?.nonEmptySingleLine {
            parts.append(category)
        }
        if let status = item.status?.nonEmptySingleLine {
            parts.append(status)
        }
        if let wordCount = item.wordCount?.nonEmptySingleLine {
            parts.append(wordCount)
        }
        guard !parts.isEmpty else { return nil }
        return parts.joined(separator: " · ")
    }

    private var normalizedDescription: String? {
        item.desc?.nonEmptySingleLine
    }

    private var chapterText: String? {
        guard let chapter = item.lastChapterTitle?.nonEmptySingleLine else { return nil }
        return chapter.hasPrefix("最新") ? chapter : String(localized: "最新：\(chapter)")
    }

    private var accessibilitySummary: String {
        var fragments = [item.bookName]
        if isInBookshelf {
            fragments.append(String(localized: "已在书架"))
        }
        if let metadata = metadataText {
            fragments.append(metadata)
        }
        if showsSourceName {
            fragments.append(String(localized: "来源：\(item.sourceName)"))
        }
        if showsOriginCount, item.originCount > 1 {
            fragments.append(String(localized: "来自 \(item.originCount) 个书源"))
        }
        if let chapterText {
            fragments.append(chapterText)
        }
        return fragments.joined(separator: "，")
    }
}

/// 书名：灯下系统字体，其它皮肤原样。
private struct FeedRowTitleFont: ViewModifier {
    func body(content: Content) -> some View {
        if AppBookFeedRowAppearanceKind.active.usesDengxiaTitleStyle {
            content.dengxiaTitle(size: 17, bold: true)
        } else {
            content.appFont(size: 16.5, weight: .semibold)
        }
    }
}
