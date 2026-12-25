//
//  EntitlementStore.swift
//  mtsk
//
//  内购权益的唯一来源。
//
//  - 购买权益来自 StoreKit 当前的已验证交易。本机记录仅用于阻止已撤销的交易恢复权益。
//  - 匹配的退款交易撤销终身版，订阅到期后失效。TestFlight 同样要求已验证的内购。
//  - 挂锁只锁动作，不删用户数据（见计划文档）。
//  - 启动时 `start()` 开始监听 `Transaction.updates`，兑换码、别的设备购买、退款都会自动刷新。
//  - 订阅到期不一定有交易事件（例如离线时）：按最近的到期时间定时重算，回到前台也重算一次。
//

import Foundation
import Combine

@MainActor
final class EntitlementStore: ObservableObject {
    enum ProductsState: Equatable {
        case idle
        case loading
        case loaded
        case failed(String)
    }

    @Published private(set) var entitlements: Set<PremiumEntitlement> = []
    @Published private(set) var purchasedEntitlements: Set<PremiumEntitlement> = []
    /// 首次 StoreKit 查询和本机撤销记录已读取，门禁可以给出本次启动的结论。
    @Published private(set) var hasResolvedEntitlements = false
    /// 这次进程里真正拿到了 StoreKit 的当前交易结果。降级（回退 Pro 主题 / 字体）只认它，
    /// 免得续订用户因旧快照的到期时间在冷启动时被误降级。
    @Published private(set) var hasResolvedStoreKit = false
    @Published private(set) var products: [PremiumProductInfo] = []
    @Published private(set) var productsState: ProductsState = .idle
    /// 正在购买的产品 ID；同一时间只允许一笔。
    @Published private(set) var purchasingProductID: String?
    @Published private(set) var isRestoring = false
    /// 需要提示给用户的一句话（成功、失败、等待批准）。
    @Published var message: String?

    private let client: PremiumStoreClient
    private let offeredProducts: [PremiumProduct]
    private let logger: AppLogger?
    private let now: () -> Date
    private let buildPolicy: PremiumBuildPolicy
    private let lifetimeCache: LifetimeEntitlementCache?
    private let snapshotCache: EntitlementSnapshotCache?
    private var currentSnapshots: [PremiumTransactionSnapshot] = []
    private var updatesTask: Task<Void, Never>?
    private var expirationTask: Task<Void, Never>?
    private var foregroundObserver: NSObjectProtocol?
    private var refreshGeneration = 0

    init(client: PremiumStoreClient, logger: AppLogger? = nil, now: @escaping () -> Date = Date.init,
         offeredProducts: [PremiumProduct] = PremiumProduct.offered,
         buildPolicy: PremiumBuildPolicy = .current,
         lifetimeCache: LifetimeEntitlementCache? = nil,
         snapshotCache: EntitlementSnapshotCache? = nil) {
        self.client = client
        self.offeredProducts = offeredProducts
        self.logger = logger
        self.now = now
        self.buildPolicy = buildPolicy
        self.lifetimeCache = buildPolicy == .storeKit ? lifetimeCache : nil
        self.snapshotCache = buildPolicy == .storeKit ? snapshotCache : nil
        if buildPolicy == .selfSigned {
            self.entitlements = Set(PremiumEntitlement.allCases)
        } else {
            lifetimeCache?.loadIfNeeded()
            if lifetimeCache?.hasInstallationPurchase == true {
                entitlements = [.pro]
            }
            if snapshotCache?.load() != nil {
                log("loaded previous StoreKit summary, awaiting current transactions")
            }
        }
    }

    /// 停止监听（测试用；App 内这个 store 与进程同寿）。
    func stop() {
        updatesTask?.cancel()
        updatesTask = nil
        expirationTask?.cancel()
        expirationTask = nil
        if let foregroundObserver {
            NotificationCenter.default.removeObserver(foregroundObserver)
            self.foregroundObserver = nil
        }
    }

    // MARK: - 查询

    func isUnlocked(_ feature: PremiumFeature) -> Bool {
        entitlements.contains(feature.requiredEntitlement)
    }

    func has(_ entitlement: PremiumEntitlement) -> Bool {
        entitlements.contains(entitlement)
    }

    var proAccessSource: ProAccessSource {
        if isSelfSignedBuild { return .selfSigned }
        if entitlements.contains(.pro) { return .purchase }
        return .none
    }

    var proStatusText: String {
        switch proAccessSource {
        case .none: return ""
        case .purchase: return PremiumEntitlement.pro.title
        case .selfSigned: return "全功能已开放"
        }
    }

    var isSelfSignedBuild: Bool { buildPolicy == .selfSigned }

    /// 权威结论已就绪：StoreKit 本次已返回，且本机撤销记录已读（或无需读取）。
    var hasAuthoritativeEntitlements: Bool {
        hasResolvedStoreKit && lifetimeCache?.hasLoaded != false
    }

    func hasResolvedAccess(to feature: PremiumFeature) -> Bool {
        isUnlocked(feature) ||
            (feature.requiredEntitlement == .pro ? hasResolvedEntitlements : hasResolvedStoreKit)
    }

    func product(_ product: PremiumProduct) -> PremiumProductInfo? {
        products.first { $0.id == product.rawValue }
    }

    // MARK: - 生命周期

    /// 开始监听交易变化并读取一次当前权益。重复调用无副作用。
    func start() {
        if isSelfSignedBuild { hasResolvedEntitlements = true; return }
        guard updatesTask == nil else { return }
        log("transaction observation started")
        log("build policy \(PremiumBuildPolicy.archiveMarker)")
        let stream = client.transactionUpdates()
        updatesTask = Task { [weak self] in
            for await delivery in stream {
                guard let self else { return }
                self.log("transaction update received")
                await self.process(delivery)
            }
        }
        if let foregroundName = AppLifecycleNotification.willEnterForeground {
            foregroundObserver = NotificationCenter.default.addObserver(
                forName: foregroundName,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in await self?.refreshEntitlements() }
            }
        }
        Task { await refreshEntitlements() }
    }

    func refreshEntitlements() async {
        if isSelfSignedBuild { hasResolvedEntitlements = true; return }
        lifetimeCache?.loadIfNeeded()
        refreshGeneration += 1
        let generation = refreshGeneration
        async let revocations = lifetimeCache == nil ? [] : client.lifetimeRevocations()
        let snapshots = await client.currentEntitlements()
        let history = await revocations
        // 启动、购买、回前台可能同时刷新；旧请求不能覆盖较新的购买或退款结果。
        guard generation == refreshGeneration, !Task.isCancelled else { return }
        for record in history { lifetimeCache?.record(record) }
        for record in snapshots.compactMap(\.lifetimeRecord) { lifetimeCache?.record(record) }
        lifetimeCache?.flush()

        currentSnapshots = snapshots
        hasResolvedStoreKit = true
        publishEntitlements()
        // 只回写来自 StoreKit 的最终结果；写入失败只影响下次冷启动速度。
        if lifetimeCache?.hasLoaded != false {
            snapshotCache?.save(grants: Self.grants(from: permittedSnapshots), resolvedAt: now())
        }
        let current = now()
        scheduleExpirationCheck(at: Self.nextExpiration(from: snapshots, now: current), now: current)
    }

    /// 当前交易里没有被本机撤销记录否决的部分。
    private var permittedSnapshots: [PremiumTransactionSnapshot] {
        currentSnapshots.filter { snapshot in
            guard let record = snapshot.lifetimeRecord else { return true }
            return lifetimeCache?.permits(record) ?? true
        }
    }

    private func publishEntitlements() {
        let purchased = Self.resolveEntitlements(from: permittedSnapshots, now: now())
        if purchased != purchasedEntitlements { purchasedEntitlements = purchased }
        var effective = purchased
        if lifetimeCache?.hasInstallationPurchase == true { effective.insert(.pro) }
        if effective != entitlements {
            log("entitlements changed \(Self.describe(entitlements)) -> \(Self.describe(effective))")
            entitlements = effective
        }
        if hasResolvedStoreKit, lifetimeCache?.hasLoaded != false, !hasResolvedEntitlements {
            hasResolvedEntitlements = true
        }
    }

    /// 把已验证、未撤销的交易转成可缓存的最小凭据。
    private static func grants(from snapshots: [PremiumTransactionSnapshot]) -> [EntitlementGrant] {
        snapshots.compactMap { snapshot in
            guard snapshot.revocationDate == nil, PremiumProduct(rawValue: snapshot.productID) != nil else { return nil }
            return EntitlementGrant(productID: snapshot.productID, expirationDate: snapshot.accessExpirationDate)
        }
    }

    private func process(_ delivery: PremiumTransactionDelivery) async {
        if let record = delivery.snapshot.lifetimeRecord, let lifetimeCache {
            lifetimeCache.loadIfNeeded()
            lifetimeCache.record(record)
            lifetimeCache.flush()
            publishEntitlements()
        }
        await refreshEntitlements()
        // A newer refresh may still be running. Persist the delivery independently
        // of whichever refresh wins, before acknowledging it to StoreKit.
        if lifetimeCache?.flush() != false { await delivery.finish() }
    }

    /// 在最近一个有效订阅到期时重算权益；没有会到期的订阅就不安排。
    private func scheduleExpirationCheck(at expiration: Date?, now current: Date) {
        expirationTask?.cancel()
        expirationTask = nil
        guard let expiration else { return }
        // 多等半秒，确保重算时 `now()` 已越过到期时间。
        let delay = max(expiration.timeIntervalSince(current), 0) + 0.5
        expirationTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            self.log("subscription expiration reached, re-evaluating")
            await self.refreshEntitlements()
        }
    }

    func loadProductsIfNeeded() async {
        switch productsState {
        case .loading, .loaded:
            return
        case .idle, .failed:
            await loadProducts()
        }
    }

    func loadProducts() async {
        if isSelfSignedBuild { return }
        guard productsState != .loading else { return }
        productsState = .loading
        do {
            let offeredIDs = Set(offeredProducts.map(\.rawValue))
            let loaded = try await client.loadProducts(ids: Array(offeredIDs))
            products = Self.sorted(loaded.filter { offeredIDs.contains($0.id) })
            let missing = offeredIDs.subtracting(products.map(\.id))
            productsState = missing.isEmpty
                ? .loaded
                : .failed("部分商品暂不可购买，请稍后重试。")
            log("products loaded count=\(loaded.count)")
        } catch {
            productsState = .failed("暂时无法连接 App Store，请检查网络后重试。")
            log("products load failed: \(error.localizedDescription)")
        }
    }

    // MARK: - 购买与恢复

    func purchase(_ product: PremiumProduct) async {
        if isSelfSignedBuild {
            message = "此自签版本已开放全部功能，无需购买。"
            return
        }
        guard offeredProducts.contains(product) else {
            message = "此商品暂未开放购买。"
            return
        }
        guard purchasingProductID == nil, !isRestoring else { return }
        purchasingProductID = product.rawValue
        defer { purchasingProductID = nil }
        log("purchase start id=\(product.rawValue)")
        do {
            let outcome = try await client.purchase(productID: product.rawValue)
            switch outcome {
            case let .purchased(delivery):
                await process(delivery)
                message = purchasedEntitlements.contains(product.entitlement)
                    ? "已解锁\(product.entitlement.title)，感谢支持！"
                    : "购买已完成，权益稍后生效；如长时间未生效，请点「恢复购买」。"
            case .pending:
                message = "购买正在等待批准，批准后会自动解锁。"
            case .cancelled:
                break
            }
        } catch {
            log("purchase failed id=\(product.rawValue): \(error.localizedDescription)")
            message = (error as? LocalizedError)?.errorDescription ?? "购买未完成，请稍后重试。"
        }
    }

    func restorePurchases() async {
        if isSelfSignedBuild {
            message = "此自签版本已开放全部功能，无需购买或恢复。"
            return
        }
        guard purchasingProductID == nil, !isRestoring else { return }
        isRestoring = true
        defer { isRestoring = false }
        log("restore start")
        do {
            try await client.sync()
            await refreshEntitlements()
            if purchasedEntitlements.isEmpty, !hasResolvedEntitlements {
                message = "暂时无法确认购买权益，请稍后重试。"
            } else if !purchasedEntitlements.contains(.pro), has(.pro) {
                message = "当前 Apple 账号未找到 Pro 购买记录，本次安装已保留此前验证的 Pro。"
            } else if purchasedEntitlements.isEmpty {
                message = String(localized: "没有找到这个 Apple ID 下的购买记录。请使用购买时的 Apple ID 登录 App Store，再点「恢复购买」。")
            } else {
                message = "已恢复：\(Self.describeForUser(purchasedEntitlements))。"
            }
            log("restore finished \(Self.describe(purchasedEntitlements))")
        } catch {
            log("restore failed: \(error.localizedDescription)")
            // 用户在登录框里点了取消也会走到这里，只给一句温和的提示。
            message = "未能完成恢复，请确认已登录 App Store 后重试。"
        }
    }

    // MARK: - 纯函数（便于测试）

    static func resolveEntitlements(from snapshots: [PremiumTransactionSnapshot], now: Date) -> Set<PremiumEntitlement> {
        var result: Set<PremiumEntitlement> = []
        for snapshot in snapshots {
            guard let product = PremiumProduct(rawValue: snapshot.productID) else { continue }
            if snapshot.revocationDate != nil { continue }
            if let expiration = snapshot.accessExpirationDate, expiration <= now { continue }
            result.insert(product.entitlement)
        }
        return result
    }

    /// 仍有效的交易里最早的到期时间。
    static func nextExpiration(from snapshots: [PremiumTransactionSnapshot], now: Date) -> Date? {
        snapshots
            .filter { PremiumProduct(rawValue: $0.productID) != nil && $0.revocationDate == nil }
            .compactMap(\.accessExpirationDate)
            .filter { $0 > now }
            .min()
    }

    /// 终身版在前，订阅按月、年排；后台多出来的未知商品放最后。
    static func sorted(_ products: [PremiumProductInfo]) -> [PremiumProductInfo] {
        let order = Dictionary(uniqueKeysWithValues: PremiumProduct.allCases.enumerated().map { ($1.rawValue, $0) })
        return products.sorted { lhs, rhs in
            (order[lhs.id] ?? Int.max, lhs.id) < (order[rhs.id] ?? Int.max, rhs.id)
        }
    }

    private static func describe(_ entitlements: Set<PremiumEntitlement>) -> String {
        entitlements.isEmpty ? "[]" : "[" + entitlements.map(\.rawValue).sorted().joined(separator: ",") + "]"
    }

    private static func describeForUser(_ entitlements: Set<PremiumEntitlement>) -> String {
        PremiumEntitlement.allCases.filter(entitlements.contains).map(\.title).joined(separator: "、")
    }

    private func log(_ message: String) {
        logger?.log("[purchase] \(message)", category: "purchase")
    }
}
