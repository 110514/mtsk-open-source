//
//  PremiumEntrySection.swift
//  mtsk
//
//  设置页顶部的 Pro 入口。是否显示由 `PremiumAvailability.isEntryVisible` 控制（正式版可见）。
//

import SwiftUI

struct PremiumEntrySection: View {
    @ObservedObject var store: EntitlementStore

    var body: some View {
        Section {
            NavigationLink {
                PremiumPaywallView(store: store)
            } label: {
                HStack(spacing: 8) {
                    Label("红笺墨语 Pro", systemImage: "crown")
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .layoutPriority(1)
                    Spacer(minLength: 8)
                    Text(statusText)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                }
            }
            .accessibilityIdentifier("settings.premium")
        } footer: {
            Text(store.isSelfSignedBuild
                 ? String(localized: "此自签版本已开放全部功能，无需购买。")
                 : String(localized: "解锁多人朗读、自定义第三方听书语音与语音包，以及灯下主题、自定义主题与字体、局域网阅读、备份导出等权益。阅读、书源与 iOS 系统朗读保持免费。"))
        }
    }

    private var statusText: String {
        [store.proStatusText, store.has(.aiListening) ? PremiumEntitlement.aiListening.title : ""]
            .filter { !$0.isEmpty }.joined(separator: "、")
    }
}
