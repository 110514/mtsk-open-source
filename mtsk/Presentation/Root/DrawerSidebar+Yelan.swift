//
//  DrawerSidebar+Yelan.swift
//  mtsk
//
//

import SwiftUI

extension DrawerSidebar {
    var yelanBody: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 22) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("我的书架").dengxiaTitle(size: 22, bold: true).foregroundStyle(InkPaper.ink)
                            .accessibilityAddTraits(.isHeader)
                        Text("\(defaultShelfCount + customShelfCounts.values.reduce(0, +)) 本藏书")
                            .appFont(size: 12).foregroundStyle(InkPaper.inkSecondary)
                    }
                    Spacer(minLength: 8)
                    DrawerMenuEditButton(
                        foreground: InkPaper.ink,
                        fill: InkPaper.surface.opacity(0.6),
                        action: onEditMenu
                    )
                    .offset(y: -6)
                }
                .padding(.horizontal, 12)

                ForEach(visibleMenuGroups) { group in
                    if group.section == .more {
                        Rectangle().fill(InkPaper.drawerHairline).frame(height: 0.5).padding(.horizontal, 12)
                    }
                    yelanMenuGroup(group.section.title, items: group.items)
                }
            }
            .padding(.horizontal, 20).padding(.top, topSpacerHeight).padding(.bottom, 40)
        }
        .accessibilityIdentifier("drawer.menu.scroll")
        // 抽屉透出液态玻璃质感。
        .drawerGlassBackground()
        .ignoresSafeArea()
    }

    private func yelanMenuGroup(_ heading: String?, items: [DrawerMenuItem]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if let heading {
                Text(heading).appFont(size: 11, weight: .medium)
                    .foregroundStyle(InkPaper.inkTertiary).padding(.leading, 12).padding(.bottom, 8)
                    .accessibilityAddTraits(.isHeader)
            }
            ForEach(items) { item in
                Button { selectItem(item) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: menuSymbol(for: item)).font(.system(size: 16)).frame(width: 22)
                        Text(menuTitle(for: item)).appFont(size: 15).lineLimit(1)
                        Spacer(minLength: 4)
                        if showsProBadge(for: item) {
                            PremiumFeatureBadge()
                        } else if let count = menuCount(for: item) { Text("\(count)").appFont(size: 12) }
                    }
                    .foregroundStyle(isChecked(item) ? InkPaper.accent : InkPaper.ink)
                    .padding(.horizontal, 12).frame(minHeight: 48)
                    .background(RoundedRectangle(cornerRadius: 10)
                        .fill(isChecked(item) ? InkPaper.accent.opacity(0.09) : .clear))
                    .contentShape(Rectangle())
                }
                .buttonStyle(AppRowHighlightButtonStyle())
                .accessibilityIdentifier("drawer.\(item.id)")
                .accessibilityAddTraits(isChecked(item) ? .isSelected : [])
            }
        }
    }
}
