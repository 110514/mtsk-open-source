//
//  DiscoverSharedComponents.swift
//  mtsk
//
//  Created by Codex on 2026/4/18.
//

import SwiftUI

struct DiscoverKeywordItem: Identifiable, Hashable {
    let id: String
    let label: String
    let dimensionID: String
    let dimensionTitle: String

    init(entry: DiscoverFilterEntry) {
        self.id = entry.id
        self.label = entry.label
        let groupTitle = entry.additionalFilters["groupTitle"]?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let filterKey = entry.filterKey?.trimmingCharacters(in: .whitespacesAndNewlines)
        let dimensionTitle = groupTitle.flatMap { $0.isEmpty ? nil : $0 }
            ?? filterKey.flatMap { $0.isEmpty ? nil : $0 }
            ?? "cat"
        self.dimensionID = dimensionTitle.lowercased()
        self.dimensionTitle = Self.displayTitle(for: dimensionTitle)
    }

    private static func displayTitle(for rawTitle: String) -> String {
        switch rawTitle.lowercased() {
        case "sex", "gender":
            return String(localized: "性别")
        case "sort", "order", "rank", "ranking":
            return String(localized: "排序")
        case "cat", "category", "type":
            return String(localized: "分类")
        default:
            return rawTitle
        }
    }
}

struct DiscoverSourceNotice: View {
    let text: String

    var body: some View {
        AppNoticeView(kind: .info, message: text)
    }
}

struct DiscoverInlineTextItem: Identifiable, Hashable {
    let id: String
    let label: String
    let isSelected: Bool
}

private struct DiscoverInlineFlowWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 320

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

/// A reference-style text flow: plain labels, bullet separators, and automatic wrapping.
/// It deliberately avoids horizontal chips so a large source taxonomy remains scannable.
struct DiscoverInlineTextFlow: View {
    let items: [DiscoverInlineTextItem]
    let onSelect: (String) -> Void
    let itemAccessibilityIdentifier: ((DiscoverInlineTextItem) -> String?)?

    @State private var availableWidth: CGFloat = 320

    init(
        items: [DiscoverInlineTextItem],
        onSelect: @escaping (String) -> Void,
        itemAccessibilityIdentifier: ((DiscoverInlineTextItem) -> String?)? = nil
    ) {
        self.items = items
        self.onSelect = onSelect
        self.itemAccessibilityIdentifier = itemAccessibilityIdentifier
    }

    var body: some View {
        let rows = makeRows(width: availableWidth)

        return VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                HStack(spacing: 0) {
                    ForEach(row) { item in
                        itemButton(item)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            GeometryReader { geometry in
                Color.clear.preference(
                    key: DiscoverInlineFlowWidthKey.self,
                    value: geometry.size.width
                )
            }
        )
        .onPreferenceChange(DiscoverInlineFlowWidthKey.self) { width in
            guard width > 0, abs(availableWidth - width) > 0.5 else { return }
            availableWidth = width
        }
    }

    private func makeRows(width: CGFloat) -> [[DiscoverInlineTextItem]] {
        guard !items.isEmpty else { return [] }

        let usableWidth = max(width, 1)
        let font = UIFont.preferredFont(forTextStyle: .body)
        var rows: [[DiscoverInlineTextItem]] = [[]]
        var rowWidth: CGFloat = 0

        for (index, item) in items.enumerated() {
            let itemWidth = estimatedWidth(for: item, index: index, font: font)
            if !rows[rows.count - 1].isEmpty, rowWidth + itemWidth > usableWidth {
                rows.append([])
                rowWidth = 0
            }
            rows[rows.count - 1].append(item)
            rowWidth += itemWidth
        }

        return rows
    }

    private func estimatedWidth(
        for item: DiscoverInlineTextItem,
        index: Int,
        font: UIFont
    ) -> CGFloat {
        let labelWidth = (item.label as NSString).size(withAttributes: [.font: font]).width
        guard index < items.count - 1 else { return labelWidth }
        return labelWidth + 20 + ("•" as NSString).size(withAttributes: [.font: font]).width
    }

    private func itemButton(_ item: DiscoverInlineTextItem) -> some View {
        let itemIndex = items.firstIndex(of: item) ?? 0

        return Button {
            onSelect(item.id)
        } label: {
            HStack(spacing: 0) {
                Text(item.label)
                if itemIndex < items.count - 1 {
                    Text("•")
                        .foregroundStyle(XiangseStyle.filterDot)
                        .padding(.horizontal, 10)
                }
            }
            .font(.body.weight(item.isSelected ? .medium : .regular))
            .foregroundStyle(item.isSelected ? XiangseStyle.accent : XiangseStyle.filterText)
        }
        .buttonStyle(.plain)
        .contentShape(Rectangle())
        .accessibilityLabel(item.label)
        .accessibilityValue(item.isSelected ? String(localized: "已选中") : String(localized: "未选中"))
        .accessibilityHint("切换发现筛选")
        .accessibilityIdentifier(itemAccessibilityIdentifier?(item) ?? item.id)
    }
}

struct DiscoverKeywordFlow: View {
    let entries: [DiscoverKeywordItem]
    let selectedEntryID: String?
    let onSelectEntry: (String) -> Void

    var body: some View {
        DiscoverInlineTextFlow(
            items: entries.map { entry in
                DiscoverInlineTextItem(
                    id: entry.id,
                    label: entry.label,
                    isSelected: selectedEntryID == entry.id
                )
            },
            onSelect: onSelectEntry
        )
    }
}

struct DiscoverBookFeedSection: View {
    let items: [SearchBookItem]
    let isLoading: Bool
    let errorMessage: String?
    let emptyMessage: String
    let isLoadingMore: Bool
    let canLoadMore: Bool
    let onLoadMore: (() async -> Void)?
    let onReachEnd: ((SearchBookItem) async -> Void)?
    let onRetry: (() -> Void)?
    let secondaryActionTitle: String?
    let onSecondaryAction: (() -> Void)?
    /// 由所属页面统一以全屏模态打开详情，列表本身不推进导航栈。
    let onSelectBook: (SearchBookItem) -> Void

    var body: some View {
        Group {
            if isLoading && items.isEmpty {
                AppPageStateView(kind: .loading, title: String(localized: "加载中…"))
            } else if let errorMessage, items.isEmpty {
                AppPageStateView(
                    kind: .error,
                    title: errorMessage,
                    systemImage: "exclamationmark.triangle",
                    actionTitle: onRetry != nil ? String(localized: "重试") : nil,
                    action: onRetry,
                    secondaryActionTitle: secondaryActionTitle,
                    secondaryAction: onSecondaryAction,
                    actionAccessibilityIdentifier: "discover.retry.button",
                    secondaryActionAccessibilityIdentifier: "discover.fallback.button"
                )
            } else if items.isEmpty {
                AppPageStateView(
                    kind: .empty,
                    title: emptyMessage,
                    systemImage: "books.vertical",
                    actionTitle: onRetry != nil ? String(localized: "重试") : nil,
                    action: onRetry,
                    secondaryActionTitle: secondaryActionTitle,
                    secondaryAction: onSecondaryAction,
                    actionAccessibilityIdentifier: "discover.retry.button",
                    secondaryActionAccessibilityIdentifier: "discover.fallback.button"
                )
            } else {
                VStack(spacing: 0) {
                    AppBookFeedGrid {
                        ForEach(items) { item in
                            VStack(spacing: 0) {
                                bookLink(for: item)
                                    .buttonStyle(AppRowHighlightButtonStyle())
                                    .task(id: item.id) {
                                        guard item.id == items.last?.id else { return }
                                        guard let onReachEnd else { return }
                                        await onReachEnd(item)
                                    }

                                if item.id != items.last?.id {
                                    Divider()
                                        .inkHairlineIfRefined()
                                        .padding(.leading, AppBookFeedRow.dividerLeadingInset)
                                }
                            }
                        }
                    }

                    if isLoadingMore {
                        ProgressView("加载更多…")
                            .padding(.vertical, AppSpacing.standard)
                    } else if canLoadMore {
                        Button("点击或继续下拉加载更多") {
                            Task {
                                guard let onLoadMore else { return }
                                await onLoadMore()
                            }
                        }
                        .buttonStyle(.plain)
                        .appFont(size: 14)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .center)
                        .padding(.vertical, AppSpacing.standard)
                    } else {
                        Text("已经全部加载完毕")
                            .appFont(size: 13)
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, alignment: .center)
                            .padding(.vertical, AppSpacing.standard)
                    }
                }
            }
        }
    }

    private func bookLink(for item: SearchBookItem) -> some View {
        Button {
            onSelectBook(item)
        } label: {
            AppBookFeedRow(item: item, showsDescription: true)
        }
    }
}
