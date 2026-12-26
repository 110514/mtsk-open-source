//
//  DrawerSidebar+Dengxia.swift
//  mtsk
//
//  灯下主题的左侧抽屉。
//  PR-T6 自 DrawerSidebar.swift 原样搬出，外观不变；由 DrawerSidebar.body 按 DrawerSidebarAppearanceKind 选用。
//

import SwiftUI

extension DrawerSidebar {
    /// 灯下抽屉：系统字体刊头，三组纯文字菜单，组间发丝线；当前书架陶土色字，不铺底。
    var dengxiaBody: some View {
        ScrollView(.vertical, showsIndicators: false) {
            VStack(alignment: .leading, spacing: 24) {
                HStack(alignment: .top, spacing: 8) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("红笺墨语").dengxiaTitle(size: 26, bold: true)
                            .foregroundStyle(InkPaper.ink)
                        Text("留一处，安放心中山海").dengxiaTitle(size: 13)
                            .foregroundStyle(InkPaper.inkSecondary)
                    }
                    Spacer(minLength: 8)
                    DrawerMenuEditButton(
                        foreground: InkPaper.ink,
                        fill: InkPaper.surface.opacity(0.6),
                        action: onEditMenu
                    )
                    .offset(y: -6)
                }
                .padding(.leading, 12)
                .padding(.bottom, 4)

                ForEach(visibleMenuGroups) { group in
                    dengxiaMenuGroup(group.section.title, items: group.items)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, topSpacerHeight)
            .padding(.bottom, 40)
        }
        .accessibilityIdentifier("drawer.menu.scroll")
        // 抽屉透出液态玻璃质感（玻璃后面是灯下的山水纸底）。
        .drawerGlassBackground()
        .ignoresSafeArea()
    }

    private func dengxiaMenuGroup(_ heading: String, items: [DrawerMenuItem]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(heading).kerning(1.2).appFont(size: 11, weight: .medium)
                .foregroundStyle(InkPaper.inkTertiary)
                .padding(.leading, 12).padding(.bottom, 4)
                .accessibilityAddTraits(.isHeader)
            ForEach(items) { item in
                Button { selectItem(item) } label: {
                    HStack(spacing: 12) {
                        Image(systemName: menuSymbol(for: item))
                            .font(.system(size: 16, weight: .light)).frame(width: 22)
                        Text(menuTitle(for: item))
                            .appFont(size: 15, weight: isChecked(item) ? .medium : .regular)
                            .lineLimit(1)
                        Spacer(minLength: 4)
                        if showsProBadge(for: item) {
                            PremiumFeatureBadge()
                        } else if let count = menuCount(for: item) {
                            Text("\(count)").appFont(size: 12)
                        } else if isChecked(item) {
                            Image(systemName: "checkmark").font(.system(size: 12, weight: .semibold))
                        }
                    }
                    .foregroundStyle(isChecked(item) ? InkPaper.accent : InkPaper.ink)
                    .padding(.horizontal, 12).frame(minHeight: 46)
                    .contentShape(Rectangle())
                }
                .buttonStyle(AppRowHighlightButtonStyle())
                .accessibilityIdentifier("drawer.\(item.id)")
                .accessibilityAddTraits(isChecked(item) ? .isSelected : [])
            }
        }
    }
}
