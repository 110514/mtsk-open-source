//
//  PremiumPaywallView.swift
//  mtsk
//
//  内购页：Pro 终身版、恢复购买、兑换代码。
//
//  价格取自 StoreKit，不写死；只展示已实现并开放销售的权益；
//  提供恢复购买及用户协议、隐私政策（与「关于我们」共用 `AppAnnouncements` 里的地址）；
//  不出现任何外部购买链接。
//

import SwiftUI
import StoreKit
#if canImport(UIKit)
import UIKit
#endif

struct PremiumPaywallView: View {
    @ObservedObject var store: EntitlementStore
    /// 从挂锁处进来时高亮的功能；从设置入口进来为 nil。
    var highlightedFeature: PremiumFeature?

    @Environment(\.openURL) private var openURL

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 12) {
                    Image(systemName: "book.closed")
                        .font(.system(size: 28, weight: .light)).foregroundStyle(Color.skin(.appTint))
                    Text("让阅读与听书更合心意").font(.title2.weight(.semibold))
                    Text("解锁多人朗读、自定义第三方语音，以及专属主题、字体、局域网阅读与云端备份。")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.vertical, 12)
            }
            if store.isSelfSignedBuild {
                Section {
                    ForEach(PremiumFeature.marketedFeatures(for: .pro), id: \.self) { feature in
                        Label(feature.title, systemImage: "checkmark.circle")
                    }
                    Label("全功能已开放", systemImage: "checkmark.seal.fill")
                        .foregroundStyle(Color.skin(.appTint))
                        .accessibilityIdentifier("premium.unlocked.selfSigned")
                } header: {
                    Text("自签版")
                } footer: {
                    Text("无需购买。云端听书仍需可用的语音服务，iCloud 功能需签名支持。")
                }
            } else {
                if let highlightedFeature, !store.isUnlocked(highlightedFeature) {
                    Section {
                        Label("「\(highlightedFeature.title)」需要\(highlightedFeature.requiredEntitlement.title)",
                              systemImage: "lock.fill")
                            .foregroundStyle(.secondary)
                            .accessibilityIdentifier("premium.highlightedFeature")
                    }
                }

                entitlementSection(.pro, products: [.proLifetime])
                if PremiumProduct.offered.contains(where: \.isSubscription) {
                    entitlementSection(.aiListening, products: [.aiListeningMonthly, .aiListeningYearly])
                }

                if case let .failed(message) = store.productsState {
                    Section {
                        Text(message).font(.footnote).foregroundStyle(.secondary)
                    }
                }

                Section {
                    Button {
                        Task { await store.restorePurchases() }
                    } label: {
                        HStack {
                            Text("恢复购买")
                            Spacer()
                            if store.isRestoring { ProgressView() }
                        }
                    }
                    .disabled(store.isRestoring || store.purchasingProductID != nil)
                    .accessibilityIdentifier("premium.restore")

                    Button("兑换代码") {
                        PremiumStoreSheets.presentOfferCodeRedemption { store.message = $0 }
                    }
                        .accessibilityIdentifier("premium.redeem")

                    if store.has(.aiListening) {
                        Button("管理订阅") {
                            PremiumStoreSheets.presentManageSubscriptions { store.message = $0 }
                        }
                            .accessibilityIdentifier("premium.manageSubscriptions")
                    }
                } footer: {
                    Text("换机或重装后点「恢复购买」即可找回，无需注册账号；若曾更换过 Apple ID，请先切回原购买账号打开或恢复一次。兑换代码请使用 App Store 官方发放的代码。")
                }

            }

            Section {
                Button("用户协议") { openURL(AppAnnouncements.termsOfServiceURL) }
                Button("隐私政策") { openURL(AppAnnouncements.privacyPolicyURL) }
            } footer: {
                Text(store.isSelfSignedBuild ? String(localized: "此版本无需购买，也不会发起自动续费。") : PremiumProduct.offered.contains(where: \.isSubscription)
                     ? String(localized: Self.subscriptionTerms) : String(localized: "终身版为一次性购买，不会自动续费。购买由 App Store 处理。"))
            }
        }
        .listStyle(.insetGrouped)
        .appSettingsSurface()
        .navigationTitle("红笺墨语 Pro")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            if !store.isSelfSignedBuild { await store.loadProductsIfNeeded() }
            await store.refreshEntitlements()
        }
        .alert("提示", isPresented: Binding(
            get: { store.message != nil },
            set: { if !$0 { dismissMessage() } }
        )) {
            Button("知道了", role: .cancel) {}
        } message: {
            Text(store.message ?? "")
        }
    }

    private func dismissMessage() {
        guard let dismissedMessage = store.message else { return }
        // SwiftUI writes the presentation binding during a view update.
        // Publish the acknowledgement after that update has finished.
        DispatchQueue.main.async {
            guard store.message == dismissedMessage else { return }
            store.message = nil
        }
    }

    static let subscriptionTerms: String.LocalizationValue = """
    AI 听书为自动续期订阅：确认购买后从 Apple ID 账户扣款；除非在当前周期结束前至少 24 小时关闭自动续订，否则订阅会自动续期并按相同价格扣款。可在「设置 > Apple ID > 订阅」中管理或取消。终身版为一次性购买，不会自动续费。
    """

    @ViewBuilder
    private func entitlementSection(_ entitlement: PremiumEntitlement, products: [PremiumProduct]) -> some View {
        Section {
            ForEach(PremiumFeature.marketedFeatures(for: entitlement), id: \.self) { feature in
                Label(feature.title, systemImage: "checkmark.circle")
                    .foregroundStyle(feature == highlightedFeature ? .primary : .secondary)
            }
            if store.has(entitlement) {
                Label("已解锁", systemImage: "checkmark.seal.fill")
                    .foregroundStyle(Color.skin(.appTint))
                    .accessibilityIdentifier("premium.unlocked.\(entitlement.rawValue)")
            } else {
                ForEach(products, id: \.self) { product in
                    purchaseRow(product)
                }
            }
        } header: {
            Text(entitlement.title)
        } footer: {
            switch entitlement {
            case .pro:
                Text(String(localized: "一次购买，永久使用。解锁多人朗读、自定义第三方听书语音与语音包，以及主题、字体、局域网阅读与备份等权益。退款后恢复默认设置，已导入的文件会保留。"))
            case .aiListening:
                Text("使用内置的官方听书模型朗读。iOS 系统朗读始终免费。")
            }
        }
    }

    @ViewBuilder
    private func purchaseRow(_ product: PremiumProduct) -> some View {
        if let info = store.product(product) {
            Button {
                Task { await store.purchase(product) }
            } label: {
                AppAdaptivePair {
                    productTitle(info.displayName, period: info.periodDescription, isSubscription: product.isSubscription)
                } second: {
                    if store.purchasingProductID == product.rawValue {
                        ProgressView()
                    } else {
                        Text(info.displayPrice)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 6)
                            .background(Color.skin(.appTint), in: Capsule())
                    }
                }
                .padding(.vertical, 2)
                .multilineTextAlignment(.leading)
                .appControlTarget()
            }
            .disabled(store.purchasingProductID != nil || store.isRestoring)
            .accessibilityIdentifier("premium.buy.\(product.rawValue)")
        } else {
            // 商品没加载到时不是按钮：「重试」要能点，不能被禁用的购买按钮连带禁掉。
            AppAdaptivePair {
                productTitle(Self.fallbackName(product), period: nil, isSubscription: product.isSubscription)
            } second: {
                priceStatus
            }
            .padding(.vertical, 2)
            .accessibilityIdentifier("premium.unavailable.\(product.rawValue)")
        }
    }

    private func productTitle(_ name: String, period: String?, isSubscription: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(name)
                .font(.body.weight(.medium))
                .foregroundStyle(.primary)
            if let period {
                Text("自动续订 · \(period)")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if !isSubscription {
                Text("一次性购买 · 永久使用")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var priceStatus: some View {
        switch store.productsState {
        case .idle, .loading:
            ProgressView()
        case .loaded:
            HStack(spacing: 8) {
                Text("暂不可购买")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                Button("重试") { Task { await store.loadProducts() } }
                    .font(.footnote.weight(.medium))
                    .buttonStyle(.borderless)
            }
        case .failed:
            Button("重试") { Task { await store.loadProducts() } }
                .font(.footnote.weight(.medium))
                .buttonStyle(.borderless)
        }
    }

    static func fallbackName(_ product: PremiumProduct) -> String {
        switch product {
        case .proLifetime: return String(localized: "Pro 终身版")
        case .aiListeningMonthly: return String(localized: "AI 听书 · 月付")
        case .aiListeningYearly: return String(localized: "AI 听书 · 年付")
        }
    }
}

/// 系统提供的兑换码和订阅管理弹窗，都需要当前的 window scene。
@MainActor
enum PremiumStoreSheets {
    static func presentOfferCodeRedemption(onFailure: @escaping (String) -> Void) {
        #if canImport(UIKit)
        // Non-consumable offer codes need iOS 16.3 according to ASC help.
        // The old iOS 15 redemption sheet only supports subscription offers.
        guard #available(iOS 16.3, *) else {
            onFailure(String(localized: "Pro 兑换代码需要 iOS 16.3 或更新版本。普通购买和恢复购买不受影响。"))
            return
        }
        guard let scene = activeScene else {
            onFailure(String(localized: "暂时无法打开兑换页面，请稍后重试。"))
            return
        }
        Task {
            do { try await AppStore.presentOfferCodeRedeemSheet(in: scene) }
            catch { onFailure(String(localized: "未能打开 App Store 兑换页面，请稍后重试。")) }
        }
        #endif
    }

    static func presentManageSubscriptions(onFailure: @escaping (String) -> Void) {
        #if canImport(UIKit)
        guard let scene = activeScene else {
            onFailure(String(localized: "暂时无法打开订阅管理，请稍后重试。"))
            return
        }
        Task {
            do { try await AppStore.showManageSubscriptions(in: scene) }
            catch { onFailure(String(localized: "未能打开订阅管理，请在系统设置中查看订阅。")) }
        }
        #endif
    }

    #if canImport(UIKit)
    private static var activeScene: UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
    }
    #endif
}
