//
//  DiscoverViewModel.swift
//  mtsk
//
//  Created by Codex on 2026/3/20.
//

import CryptoKit
import Foundation

@MainActor
final class DiscoverViewModel: ObservableObject {
    @Published private(set) var sourceCatalog = DiscoverSourceCatalog([])
    var sources: [SourceSummary] { sourceCatalog.sources }
    private(set) var hasLoadedSourceCatalog = false
    @Published private(set) var selectedSource: StoredSource?
    @Published private(set) var currentDiscoverMode: DiscoverMode = .category
    @Published private(set) var categoryEntries: [DiscoverFilterEntry] = []
    @Published private(set) var rankingEntries: [DiscoverFilterEntry] = []
    /// 书源 `discoverData` 声明的统计入口（喜欢数、观看量等），只在精选布局的「数据」标签展示。
    @Published private(set) var dataEntries: [DiscoverFilterEntry] = []
    @Published private(set) var sourceActionTabs: [DiscoverFilterEntry] = []
    @Published private(set) var activeEntries: [DiscoverFilterEntry] = [] {
        didSet { activeEntriesRevision &+= 1 }
    }
    /// Bumped on every `activeEntries` assignment. The view keys its layout and highlight
    /// caches on it instead of hashing thousands of entries on each `body` evaluation.
    private(set) var activeEntriesRevision = 0
    @Published private(set) var selectedEntry: DiscoverFilterEntry?
    @Published private(set) var items: [SearchBookItem] = []
    /// The `detailUrl`s currently in `items`. Every change to `items` goes through
    /// `clearItems()`, `replaceItems(with:)` or `appendPageOutput`, so the two never drift.
    private var itemIndex = DiscoverItemIndex()
    @Published private(set) var isLoading = false
    @Published private(set) var isLoadingMore = false
    @Published private(set) var canLoadMore = false
    @Published private(set) var currentPage = 1
    @Published private(set) var errorMessage: String?
    @Published private(set) var sourceResolution: DiscoverSourceResolution?
    @Published private(set) var fallbackTrace: [String] = []
    @Published private(set) var bookListIdentity = "discover.empty"
    @Published private(set) var latestLoadHint: String?
    @Published private(set) var hiddenEmptyEntryCount = 0
    /// 新版发现筛选：菜单里的标题与控件（select/toggle/button/text），按脚本给出的顺序。
    @Published private(set) var exploreControls: [ExploreMenuItem] = []
    /// 控件当前值（脚本里的 `infoMap`）。
    @Published private(set) var exploreInfo: [String: String] = [:]
    @Published private(set) var exploreControlNotice: String?
    @Published private(set) var isRunningExploreControl = false
    @Published var isSourceSheetPresented = false
    @Published private(set) var curatedReloadRevision = 0

    private enum StorageKey {
        static let preferredSourceAlias = "discover.preferredSourceAlias"
        static let preferredMode = "discover.preferredMode"
        static let preferredEntryLabel = "discover.preferredEntryLabel"
        static let preferredEntryLabelsBySource = "discover.preferredEntryLabelsBySource"
        static let preferredActionKeysBySource = "discover.preferredActionKeysBySource"
        static let hiddenEmptyEntryTimestampsBySource = "discover.hiddenEmptyEntryTimestampsBySource"
    }

    private let sourceRepository: SQLiteSourceRepository
    private let fetchSourceBookWorldUseCase: FetchSourceBookWorldUseCase
    private let discoverEntryResolver: DiscoverEntryResolver
    /// 「数据」标签按需读取作品详情统计；未注入时数据页仍显示书单但不显示数值。
    private let fetchBookDetailUseCase: FetchBookDetailUseCase?
    private var catalogRefreshesInFlight = 0
    private var initialSourceCatalogLoad: Task<Void, Never>?
    private let userDefaults: UserDefaults
    private var activeLoadToken = UUID()
    private var sourceSelectionToken = UUID()
    private var activeBookWorldTask: Task<FetchSourceBookWorldOutput, Error>?
    private var deferredCancellationTask: Task<Void, Never>?
    private var sourceSwitchTask: Task<Void, Never>?
    /// 正在进行的书源切换；切换期间分类还没换成新书源的，loadIfNeeded 不能拿旧分类去请求。
    private var inFlightSwitchToken: UUID?
    /// 发现页离开屏幕（cancelActiveLoads）到重新出现（activateAndLoadIfNeeded）之间为 true：
    /// 这期间跑完的切换不加载首屏，等页面重新出现时由 loadIfNeeded 接上。
    private(set) var isDeactivated = false
    private var loadingEntryKey: DiscoverLoadKey?
    private var loadedEntryKey: DiscoverLoadKey?
    private var entryActionOverrides: [String: NormalizedSourceAction] = [:]
    private var activeRequestKey: DiscoverBookWorldRequestKey?
    private var bookWorldCache = DiscoverBookWorldCache()
    private let inFlightBookWorldRequests = SharedAsyncRequestStore<FetchSourceBookWorldOutput>()
    private var allEntries: [DiscoverFilterEntry] = []
    private var sourceActionEntries: [String: [DiscoverFilterEntry]] = [:]
    private var resolvedMenuSourceAlias: String?
    private var hiddenEmptyEntryTimesBySource: [String: [String: Date]] = [:]
    private let hiddenEmptyEntryTTL: TimeInterval = 6 * 60 * 60
    private var structuralFailureCountsBySource: [String: Int] = [:]
    private let structuralFailureAutoProbeLimit = 2
    /// Set by RootView; catalog/entry failures land in exports when present.
    private let appLogger: AppLogger?
    private let onInvalidateResponseCache: ((StoredSource) -> Void)?
    private let cookieManager: CookieManager
    private let exploreInfoStore: ExploreInfoStore
    private let fetchSourceForSync: (@Sendable (String) async throws -> StoredSource?)?
    private var settingsRoundTripBaseline: SourceRoundTripBaseline?
    private var authSheetBaseline: SourceRoundTripBaseline?
    private var failedLoginFormTransitionsBySource: [String: [SourceFailedLoginFormTransition]] = [:]
    private var pendingAuthChangedAliases: Set<String> = []
    /// 香色源发现页的旧页镜像与后台新旧比对（见 `DiscoverPageMirrorCoordinator`）。
    private let mirrorStore: DiscoverPageMirrorStore
    private let mirrorExpiry: TimeInterval
    /// 镜像编排：读写快照、后台校验去重 / 取消 / 差异计算；界面状态（提示、是否仍停在旧页）仍留在本类型。
    private lazy var mirrorCoordinator: DiscoverPageMirrorCoordinator = {
        let useCase = fetchSourceBookWorldUseCase
        return DiscoverPageMirrorCoordinator(
            store: mirrorStore,
            expiry: mirrorExpiry,
            freshOutputProvider: { request in
                try await useCase.execute(
                    sourceAlias: request.source.alias,
                    category: request.entry.actionKey,
                    filterKey: request.entry.filterKey,
                    filterValue: request.entry.filterValue,
                    extraFilters: request.entry.additionalFilters,
                    preferredGroup: request.entry.group,
                    actionOverride: request.actionOverride,
                    pageIndex: request.requestKey.pageIndex,
                    allowAutoFallback: false
                )
            }
        )
    }()
    /// 当前列表来自尚未校验的旧页镜像；离开再回到发现页时据此重新拉起后台校验。
    private var mirrorBackedLoadKey: DiscoverLoadKey?
    /// 旧页镜像相关的轻提示（后台更新失败、有新内容待刷新等）。
    @Published private(set) var mirrorNotice: String?

    private struct SourceRuntimeSettingsSnapshot: Equatable {
        let alias: String
        let sourceVariableDigest: Data
        let authLoginInfoDigest: Data
        let fallbackLoginInfoDigest: Data
        let loginHeaderDigest: Data
        let exploreInfoDigest: Data
        let xbsScriptSharingGrant: String?
        let xbsReadingPreferencesGrant: String?
        let xbsCopyCacheSignature: String?
    }

    private struct SourceRoundTripBaseline {
        let id = UUID()
        let source: StoredSource
        let runtimeSettings: SourceRuntimeSettingsSnapshot
    }

    private struct DiscoverLoadKey: Equatable {
        let sourceAlias: String
        let entryID: String
        let filters: [String: String]

        init(sourceAlias: String, entry: DiscoverFilterEntry) {
            self.sourceAlias = sourceAlias
            self.entryID = entry.id
            self.filters = entry.additionalFilters
        }
    }

    init(
        sourceRepository: SQLiteSourceRepository,
        fetchSourceBookWorldUseCase: FetchSourceBookWorldUseCase,
        discoverEntryResolver: DiscoverEntryResolver,
        userDefaults: UserDefaults = .standard,
        appLogger: AppLogger? = nil,
        onInvalidateResponseCache: ((StoredSource) -> Void)? = nil,
        cookieManager: CookieManager = .shared,
        exploreInfoStore: ExploreInfoStore = .shared,
        fetchSourceForSync: (@Sendable (String) async throws -> StoredSource?)? = nil,
        fetchBookDetailUseCase: FetchBookDetailUseCase? = nil,
        mirrorStore: DiscoverPageMirrorStore = .shared,
        mirrorExpiry: TimeInterval = 24 * 60 * 60
    ) {
        self.sourceRepository = sourceRepository
        self.fetchSourceBookWorldUseCase = fetchSourceBookWorldUseCase
        self.discoverEntryResolver = discoverEntryResolver
        self.fetchBookDetailUseCase = fetchBookDetailUseCase
        self.mirrorStore = mirrorStore
        self.mirrorExpiry = mirrorExpiry
        self.userDefaults = userDefaults
        self.appLogger = appLogger
        self.onInvalidateResponseCache = onInvalidateResponseCache
        self.cookieManager = cookieManager
        self.exploreInfoStore = exploreInfoStore
        self.fetchSourceForSync = fetchSourceForSync
        self.hiddenEmptyEntryTimesBySource = Self.restoreHiddenEmptyEntryTimes(from: userDefaults)
        MemoryPressureCoordinator.shared.register(self)
    }

    deinit {
        MemoryPressureCoordinator.shared.unregister(self)
    }

    func loadIfNeeded() async {
        if selectedSource != nil {
            guard items.isEmpty,
                  !isLoading,
                  !isLoadingMore,
                  inFlightSwitchToken == nil,
                  loadedEntryKey == nil,
                  loadingEntryKey == nil,
                  let selectedEntry
            else {
                return
            }
            await loadEntry(selectedEntry, allowAutoFallback: false, autoAdvanceFromEmpty: true)
            return
        }
        await load()
    }

    func activate() {
        isDeactivated = false
        cancelDeferredCancellationReset()
        if activeBookWorldTask == nil, inFlightSwitchToken == nil {
            if isLoading {
                isLoading = false
            }
            if isLoadingMore {
                isLoadingMore = false
            }
        }
        resumeMirrorRevalidationIfNeeded()
    }

    func activateAndLoadIfNeeded() async {
        activate()
        await loadIfNeeded()
    }

    /// 设置页首屏与返回时的变化比对使用同一份书源。
    var settingsSource: StoredSource? { settingsRoundTripBaseline?.source }

    func beginSettingsRoundTrip(for source: StoredSource) {
        failedLoginFormTransitionsBySource.removeValue(forKey: source.alias)
        settingsRoundTripBaseline = SourceRoundTripBaseline(
            source: source,
            runtimeSettings: runtimeSettingsSnapshot(for: source)
        )
    }

    func markAuthStateChanged(for sources: [StoredSource]) {
        for source in sources {
            pendingAuthChangedAliases.insert(source.alias)
            failedLoginFormTransitionsBySource.removeValue(forKey: source.alias)
        }
    }

    func recordFailedLoginFormTransition(_ transition: SourceFailedLoginFormTransition) {
        guard settingsRoundTripBaseline?.source.alias == transition.sourceAlias
                || authSheetBaseline?.source.alias == transition.sourceAlias else {
            return
        }
        var list = failedLoginFormTransitionsBySource[transition.sourceAlias, default: []]
        if list.count >= 32 {
            list.removeFirst(list.count - 31)
        }
        list.append(transition)
        failedLoginFormTransitionsBySource[transition.sourceAlias] = list
    }

    func beginAuthSheetObservation(for sourceAlias: String) {
        if let current = selectedSource, current.alias == sourceAlias {
            if settingsRoundTripBaseline?.source.alias != sourceAlias {
                failedLoginFormTransitionsBySource.removeValue(forKey: sourceAlias)
            }
            authSheetBaseline = SourceRoundTripBaseline(
                source: current,
                runtimeSettings: runtimeSettingsSnapshot(for: current)
            )
        } else {
            authSheetBaseline = nil
        }
    }

    func clearAuthSheetObservation(for sourceAlias: String) {
        if authSheetBaseline?.source.alias == sourceAlias {
            authSheetBaseline = nil
            if settingsRoundTripBaseline?.source.alias != sourceAlias {
                failedLoginFormTransitionsBySource.removeValue(forKey: sourceAlias)
            }
        }
    }

    func consumeAuthSheetRefreshIfNeeded(closedSourceAlias: String) -> Bool {
        let baseline = authSheetBaseline
        authSheetBaseline = nil
        guard let current = selectedSource else { return false }
        let failedTransitions = failedLoginFormTransitionsBySource.removeValue(forKey: current.alias) ?? []
        if pendingAuthChangedAliases.remove(current.alias) != nil {
            return true
        }
        if let baseline, baseline.source.alias == current.alias, closedSourceAlias == current.alias {
            if Self.hasSourceRuleChanged(from: baseline.source, to: current) {
                return true
            }
            return Self.hasRuntimeSettingsChanged(
                from: baseline.runtimeSettings,
                to: runtimeSettingsSnapshot(for: current),
                failedLoginTransitions: failedTransitions
            )
        }
        return false
    }

    func activateAndSyncAfterAppear() async {
        activate()
        guard let current = selectedSource else {
            settingsRoundTripBaseline = nil
            await loadIfNeeded()
            return
        }
        let currentAlias = current.alias
        if let roundTrip = settingsRoundTripBaseline, roundTrip.source.alias == currentAlias {
            let liveSource: StoredSource?
            do {
                if let fetchSourceForSync {
                    liveSource = try await fetchSourceForSync(currentAlias)
                } else {
                    liveSource = try await sourceRepository.fetchSource(alias: currentAlias)
                }
            } catch is CancellationError {
                if selectedSource?.alias != currentAlias,
                   settingsRoundTripBaseline?.id == roundTrip.id {
                    settingsRoundTripBaseline = nil
                }
                return
            } catch {
                if selectedSource?.alias != currentAlias || settingsRoundTripBaseline?.id != roundTrip.id {
                    if settingsRoundTripBaseline?.id == roundTrip.id {
                        settingsRoundTripBaseline = nil
                    }
                    return
                }
                guard !Task.isCancelled, !isDeactivated else { return }
                errorMessage = error.localizedDescription
                appLogger?.log(
                    "discover source refresh check failed: sourceID=\(currentAlias) error=\(error.localizedDescription)",
                    category: .source,
                    level: .error
                )
                return
            }
            if selectedSource?.alias != currentAlias || settingsRoundTripBaseline?.id != roundTrip.id {
                if settingsRoundTripBaseline?.id == roundTrip.id {
                    settingsRoundTripBaseline = nil
                }
                return
            }
            guard !Task.isCancelled, !isDeactivated else { return }
            settingsRoundTripBaseline = nil
            let hasPendingAuthChange = pendingAuthChangedAliases.remove(currentAlias) != nil
            let failedTransitions = failedLoginFormTransitionsBySource.removeValue(forKey: currentAlias) ?? []
            guard let live = liveSource,
                  live.alias == currentAlias,
                  SourceSummary(live).isDiscoverEligible else {
                await refreshSourceCatalog()
                guard !Task.isCancelled, !isDeactivated else { return }
                if let replacement = selectedSource,
                   replacement.alias != currentAlias,
                   SourceSummary(replacement).isDiscoverEligible {
                    await loadIfNeeded()
                }
                return
            }
            let ruleChanged = Self.hasSourceRuleChanged(from: roundTrip.source, to: live)
            let stateChanged = Self.hasRuntimeSettingsChanged(
                from: roundTrip.runtimeSettings,
                to: runtimeSettingsSnapshot(for: live),
                failedLoginTransitions: failedTransitions
            )
            if ruleChanged || stateChanged || hasPendingAuthChange {
                if ruleChanged {
                    selectedSource = live
                }
                await refreshCurrentSource()
                return
            }
            await loadIfNeeded()
            return
        }
        settingsRoundTripBaseline = nil
        if pendingAuthChangedAliases.remove(currentAlias) != nil {
            failedLoginFormTransitionsBySource.removeValue(forKey: currentAlias)
            await refreshCurrentSource()
            return
        }
        await loadIfNeeded()
    }

    private func runtimeSettingsSnapshot(for source: StoredSource) -> SourceRuntimeSettingsSnapshot {
        let authKey = source.cookiePartitionKey
        let legadoKey = source.source.legadoSource?.bookSourceUrl ?? source.bookSourceUrl
        let cookieKeys = legadoKey == authKey ? [authKey] : [authKey, legadoKey]

        let variableParts = cookieKeys.map { key in
            "\(key)=\(Self.canonicalJSONString(cookieManager.getSourceVariable(for: key)))"
        }.joined(separator: "\u{1e}")
        let authLoginInfoDigest = SourceFailedLoginFormTransition.loginInfoDigest(
            sourceKey: authKey,
            map: cookieManager.getLoginInfoMap(for: authKey)
        )
        let fallbackLoginInfoDigest = legadoKey == authKey
            ? Data()
            : SourceFailedLoginFormTransition.loginInfoDigest(
                sourceKey: legadoKey,
                map: cookieManager.getLoginInfoMap(for: legadoKey)
            )
        let loginHeaderParts = cookieKeys.map { key in
            "\(key)=\(Self.canonicalSortedDictionary(cookieManager.getLoginHeaderMap(for: key)))"
        }.joined(separator: "\u{1e}")
        let exploreInfoText = source.source.legadoSource.map {
            Self.canonicalSortedDictionary(exploreInfoStore.infoMap(forSource: $0.bookSourceUrl))
        } ?? ""

        let isNativeXBS = SourceRuntimeEngine.isNativeXiangse(source.normalized.ruleEngine)
        let sharingGrant = isNativeXBS ? userDefaults.string(forKey: "xbs.scriptSharing." + source.alias) : nil
        let readingPrefGrant = isNativeXBS ? userDefaults.string(forKey: "xbs.readingPreferences." + source.alias) : nil
        let copyCacheSignature = isNativeXBS
            ? userDefaults.string(forKey: "xbs.copyCache." + source.alias)?
                .split(separator: ".", maxSplits: 1)
                .first
                .map(String.init)
            : nil

        return SourceRuntimeSettingsSnapshot(
            alias: source.alias,
            sourceVariableDigest: Self.sha256Digest(variableParts),
            authLoginInfoDigest: authLoginInfoDigest,
            fallbackLoginInfoDigest: fallbackLoginInfoDigest,
            loginHeaderDigest: Self.sha256Digest(loginHeaderParts),
            exploreInfoDigest: Self.sha256Digest(exploreInfoText),
            xbsScriptSharingGrant: sharingGrant,
            xbsReadingPreferencesGrant: readingPrefGrant,
            xbsCopyCacheSignature: copyCacheSignature
        )
    }

    private static func hasSourceRuleChanged(from baseline: StoredSource, to live: StoredSource) -> Bool {
        if baseline.updatedAt == live.updatedAt,
           baseline.importedAt == live.importedAt,
           baseline.normalized.isEnabled == live.normalized.isEnabled,
           StoredSource.sameUTF8Bytes(baseline.alias, live.alias),
           StoredSource.sameUTF8Bytes(baseline.rawJSON, live.rawJSON) {
            return false
        }
        if !StoredSource.sameUTF8Bytes(baseline.rawJSON, live.rawJSON) {
            return true
        }
        return baseline.source != live.source || baseline.normalized != live.normalized
    }

    private static func hasRuntimeSettingsChanged(
        from baseline: SourceRuntimeSettingsSnapshot,
        to current: SourceRuntimeSettingsSnapshot,
        failedLoginTransitions: [SourceFailedLoginFormTransition]
    ) -> Bool {
        if baseline.sourceVariableDigest != current.sourceVariableDigest
            || baseline.fallbackLoginInfoDigest != current.fallbackLoginInfoDigest
            || baseline.loginHeaderDigest != current.loginHeaderDigest
            || baseline.exploreInfoDigest != current.exploreInfoDigest
            || baseline.xbsScriptSharingGrant != current.xbsScriptSharingGrant
            || baseline.xbsReadingPreferencesGrant != current.xbsReadingPreferencesGrant
            || baseline.xbsCopyCacheSignature != current.xbsCopyCacheSignature {
            return true
        }
        return !isExplainedByFailedLoginFormOnly(
            from: baseline.authLoginInfoDigest,
            to: current.authLoginInfoDigest,
            transitions: failedLoginTransitions
        )
    }

    private static func isExplainedByFailedLoginFormOnly(
        from baselineDigest: Data,
        to currentDigest: Data,
        transitions: [SourceFailedLoginFormTransition]
    ) -> Bool {
        if baselineDigest == currentDigest {
            return true
        }
        guard !transitions.isEmpty else {
            return false
        }
        var visited: Set<Data> = [baselineDigest]
        var frontier: [Data] = [baselineDigest]
        while let digest = frontier.popLast() {
            for transition in transitions where transition.beforeLoginInfoDigest == digest {
                let next = transition.afterLoginInfoDigest
                if next == currentDigest {
                    return true
                }
                if visited.insert(next).inserted {
                    frontier.append(next)
                }
            }
        }
        return false
    }

    private static func canonicalJSONString(_ raw: String?) -> String {
        guard let raw, !raw.isEmpty else { return "" }
        guard let data = raw.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data),
              JSONSerialization.isValidJSONObject(object),
              let normalized = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]),
              let string = String(data: normalized, encoding: .utf8) else {
            return raw
        }
        return string
    }

    private static func canonicalSortedDictionary(_ map: [String: String]) -> String {
        guard !map.isEmpty else { return "" }
        return map.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\u{1f}")
    }

    private static func sha256Digest(_ text: String) -> Data {
        Data(SHA256.hash(data: Data(text.utf8)))
    }

    func loadSourceCatalogIfNeeded() async {
        guard selectedSource == nil || sources.isEmpty else { return }
        guard catalogRefreshesInFlight == 0 else { return }
        if let initialSourceCatalogLoad {
            await initialSourceCatalogLoad.value
            return
        }
        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            await self.load(loadFirstEntry: false)
        }
        initialSourceCatalogLoad = task
        defer { initialSourceCatalogLoad = nil }
        await task.value
    }

    /// 书源库变化（删除/导入/启用）后刷新发现书源列表。
    /// 当前选中的书源若还在，只更新列表不动浏览位置；若已被删除则切到
    /// 第一个可用书源；全删光则清空选择。
    func refreshSourceCatalog() async {
        catalogRefreshesInFlight += 1
        defer { catalogRefreshesInFlight -= 1 }
        // A library update can arrive while startup is still reading the same catalog.
        // Finish that selection before comparing the current source against the new list.
        await initialSourceCatalogLoad?.value
        guard !Task.isCancelled else { return }
        do {
            let enabledSources = try await sourceRepository.fetchSummaries()
            let discoverSources = Self.deduplicatedDiscoverSources(
                enabledSources.filter(\.isDiscoverEligible)
            )
            sourceCatalog = DiscoverSourceCatalog(discoverSources)
            if let current = selectedSource,
               let refreshed = discoverSources.first(where: { $0.alias == current.alias }) {
                if SourceSummary(current) != refreshed {
                    await switchSource(refreshed)
                }
                return
            }
            invalidateInFlightLoads()
            let preferred = restorePreferredSourceAlias().flatMap { alias in
                discoverSources.first(where: { $0.alias == alias })
            }
            guard let first = preferred ?? discoverSources.first else {
                selectedSource = nil
                categoryEntries = []
                rankingEntries = []
                dataEntries = []
                sourceActionTabs = []
                sourceActionEntries = [:]
                allEntries = []
                activeEntries = []
                selectedEntry = nil
                clearItems()
                resetPagination()
                sourceResolution = nil
                fallbackTrace = []
                bookListIdentity = "discover.empty"
                loadingEntryKey = nil
                loadedEntryKey = nil
                mirrorBackedLoadKey = nil
                mirrorNotice = nil
                errorMessage = String(localized: "还没有可用发现书源，请先导入带 exploreUrl 且启用发现的书源。")
                return
            }
            await switchSource(first)
        } catch {
            errorMessage = error.localizedDescription
            appLogger?.log("discover catalog load failed: error=\(error.localizedDescription)", category: .source, level: .error)
        }
    }

    func cancelActiveLoads() {
        isDeactivated = true
        invalidateInFlightLoads()
    }

    private func invalidateInFlightLoads() {
        let cancellationToken = UUID()
        activeLoadToken = cancellationToken
        activeBookWorldTask?.cancel()
        activeBookWorldTask = nil
        loadingEntryKey = nil
        activeRequestKey = nil
        cancelMirrorRevalidations()
        deferredCancellationTask?.cancel()
        deferredCancellationTask = Task { @MainActor [weak self] in
            // RootView.onChange and DiscoverView.onDisappear can run while
            // SwiftUI is evaluating the current AttributeGraph transaction.
            // Invalidate the request synchronously, then publish loading-state
            // changes only after that view update has completed.
            await Task.yield()
            guard !Task.isCancelled,
                  let self,
                  self.activeLoadToken == cancellationToken
            else {
                return
            }
            self.deferredCancellationTask = nil
            if self.isLoading {
                self.isLoading = false
            }
            if self.isLoadingMore {
                self.isLoadingMore = false
            }
        }
    }

    func load(loadFirstEntry: Bool = true) async {
        hasLoadedSourceCatalog = true
        cancelDeferredCancellationReset()
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let enabledSources = try await sourceRepository.fetchSummaries()
            let discoverSources = Self.deduplicatedDiscoverSources(
                enabledSources.filter(\.isDiscoverEligible)
            )
            sourceCatalog = DiscoverSourceCatalog(discoverSources)
            guard let first = discoverSources.first else {
                errorMessage = String(localized: "还没有可用发现书源，请先导入带 exploreUrl 且启用发现的书源。")
                return
            }

            if let current = selectedSource,
               let refreshed = discoverSources.first(where: { $0.alias == current.alias }) {
                guard let loaded = try await sourceRepository.fetchSource(alias: refreshed.alias) else { return }
                try Task.checkCancellation()
                await applySource(
                    loaded,
                    preferredGroup: restorePreferredMode()?.filterGroup ?? currentDiscoverMode.filterGroup,
                    preferredLabel: restorePreferredEntryLabel(for: refreshed.alias) ?? selectedEntry?.label
                )
                return
            }

            if let preferredAlias = restorePreferredSourceAlias(),
               let preferredSource = discoverSources.first(where: { $0.alias == preferredAlias }) {
                await switchSource(preferredSource)
                if loadFirstEntry {
                    await loadIfNeeded()
                }
                return
            }

            await switchSource(first)
            if loadFirstEntry {
                await loadIfNeeded()
            }
        } catch {
            errorMessage = error.localizedDescription
            appLogger?.log("discover catalog load failed: error=\(error.localizedDescription)", category: .source, level: .error)
        }
    }

    func switchSource(_ summary: SourceSummary) async {
        let task = switchSummary(summary, loadFirstEntry: false)
        await withTaskCancellationHandler { await task.value } onCancel: { task.cancel() }
    }

    @discardableResult
    func startSourceSwitch(_ summary: SourceSummary) -> Task<Void, Never> {
        switchSummary(summary, loadFirstEntry: true)
    }

    private func switchSummary(_ summary: SourceSummary, loadFirstEntry: Bool) -> Task<Void, Never> {
        sourceSwitchTask?.cancel()
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            do {
                guard let source = try await self.sourceRepository.fetchSource(alias: summary.alias) else {
                    throw ReaderError.storageFailure(String(localized: "书源已删除：\(summary.name)"))
                }
                try Task.checkCancellation()
                await self.performSwitchSource(source)
                guard loadFirstEntry, !Task.isCancelled, !self.isDeactivated,
                      self.selectedSource?.alias == summary.alias else { return }
                await self.loadIfNeeded()
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled else { return }
                self.errorMessage = error.localizedDescription
            }
        }
        sourceSwitchTask = task
        return task
    }

    /// 连续点选书源时，新的切换取消上一次：旧书源的分类脚本不再继续占着线程跑，
    /// 取消会一直传到脚本里同步等待的网络请求（见 LegadoHTTPTransport.performSyncOnce）。
    func switchSource(_ source: StoredSource) async {
        sourceSwitchTask?.cancel()
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self else { return }
            await self.performSwitchSource(source)
        }
        sourceSwitchTask = task
        await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
        }
    }

    /// 切换书源页选中后调用：页面已经先关了，切换和首屏加载在这里跑，加载中和错误由发现页自己显示。
    /// 和 switchSource 共用一个任务槽，连续选两个书源时只认最后一次：先选的那次被取消，
    /// 既不会接着加载首屏，已经发出的请求结果也会因 activeLoadToken 过期被 loadEntry 丢掉。
    /// 切换跑完时发现页已经离开屏幕就不加载首屏，免得在书架上还替发现页发请求。
    @discardableResult
    func startSourceSwitch(_ source: StoredSource) -> Task<Void, Never> {
        sourceSwitchTask?.cancel()
        let task = Task<Void, Never> { @MainActor [weak self] in
            guard let self, !Task.isCancelled else { return }
            await self.performSwitchSource(source)
            guard !Task.isCancelled,
                  !self.isDeactivated,
                  self.selectedSource?.alias == source.alias else { return }
            await self.loadIfNeeded()
        }
        sourceSwitchTask = task
        return task
    }

    private func performSwitchSource(_ source: StoredSource) async {
        guard !Task.isCancelled else { return }
        cancelDeferredCancellationReset()
        let authChanged = pendingAuthChangedAliases.remove(source.alias) != nil
        if !authChanged,
           let currentSource = selectedSource,
           currentSource.alias == source.alias,
           currentSource.rawJSON == source.rawJSON,
           currentSource.source == source.source,
           currentSource.normalized == source.normalized,
           let currentEntry = selectedEntry {
            let currentKey = DiscoverLoadKey(sourceAlias: source.alias, entry: currentEntry)
            if loadedEntryKey == currentKey, loadingEntryKey == nil {
                isSourceSheetPresented = false
                return
            }
        }

        cancelMirrorRevalidations()
        mirrorBackedLoadKey = nil
        mirrorNotice = nil
        let sourceDefinitionChanged = authChanged || (
            selectedSource?.alias == source.alias && (
                selectedSource?.rawJSON != source.rawJSON
                    || selectedSource?.source != source.source
                    || selectedSource?.normalized != source.normalized
            )
        )
        if sourceDefinitionChanged {
            bookWorldCache.removeAll()
            hiddenEmptyEntryTimesBySource[source.alias] = nil
            persistHiddenEmptyEntryTimes()
        }
        settingsRoundTripBaseline = nil
        authSheetBaseline = nil
        failedLoginFormTransitionsBySource.removeValue(forKey: source.alias)
        let switchToken = UUID()
        activeLoadToken = switchToken
        activeBookWorldTask?.cancel()
        activeBookWorldTask = nil
        loadingEntryKey = nil
        loadedEntryKey = nil
        // 切换书源页选中就关，切换在发现页上进行：旧书源的分类、筛选和书单先清掉并显示加载中，
        // 新书源名下不能还点得到旧书源的内容；页面重新出现时的 loadIfNeeded 也因 isLoading 让路，
        // 不会拿旧书源的分类去请求新书源。
        allEntries = []
        categoryEntries = []
        rankingEntries = []
        dataEntries = []
        sourceActionTabs = []
        sourceActionEntries = [:]
        activeEntries = []
        selectedEntry = nil
        exploreControls = []
        clearItems()
        resetPagination()
        sourceResolution = nil
        errorMessage = nil
        isLoading = true
        isLoadingMore = false
        inFlightSwitchToken = switchToken
        defer {
            if inFlightSwitchToken == switchToken {
                inFlightSwitchToken = nil
            }
            // 被更新的切换或加载接手时，isLoading 归它管。
            if activeLoadToken == switchToken {
                isLoading = false
            }
        }
        structuralFailureCountsBySource[source.alias] = 0
        if sourceDefinitionChanged {
            // 规则或登录态变了：旧页镜像同步作废，即使新加载失败也不能拿旧规则的页面兜底。
            await mirrorCoordinator.removeAll(sourceAlias: source.alias)
            guard !Task.isCancelled, activeLoadToken == switchToken else { return }
        }
        let preferredMode = restorePreferredMode() ?? .category
        persistPreferredSourceAlias(source.alias)
        await applySource(source, preferredGroup: preferredMode.filterGroup, preferredLabel: restorePreferredEntryLabel(for: source.alias))
        guard !Task.isCancelled, selectedSource?.alias == source.alias else { return }
        persistPreferredMode(currentDiscoverMode)
        persistPreferredEntryLabel(selectedEntry?.label, for: source.alias)
        clearItems()
        resetPagination()
        sourceResolution = DiscoverSourceResolution(
            originalSource: source.alias,
            activeSource: source.alias,
            fallbackApplied: false
        )
        fallbackTrace = []
        if selectedEntry == nil {
            let failure = await discoverEntryResolver.failureMessage(for: source)
            guard selectedSource?.alias == source.alias else { return }
            errorMessage = failure ?? String(localized: "这个书源没有可浏览分类。")
            return
        }
        errorMessage = nil
    }

    func switchDiscoverMode() async {
        let nextMode: DiscoverMode = currentDiscoverMode == .category ? .ranking : .category
        await selectDiscoverMode(nextMode)
    }

    func selectDiscoverMode(_ mode: DiscoverMode) async {
        guard currentDiscoverMode != mode else { return }
        cancelDeferredCancellationReset()
        activeLoadToken = UUID()
        activeBookWorldTask?.cancel()
        activeBookWorldTask = nil
        isLoadingMore = false
        loadingEntryKey = nil
        let previousLoadedKey = loadedEntryKey
        currentDiscoverMode = mode
        persistPreferredMode(currentDiscoverMode)
        activeEntries = currentDiscoverMode == .category ? categoryEntries : rankingEntries
        selectedEntry = activeEntries.first(where: { $0.group == currentDiscoverMode.filterGroup }) ?? activeEntries.first
        persistPreferredEntryLabel(selectedEntry?.label, for: selectedSource?.alias)
        errorMessage = nil

        guard let firstEntry = selectedEntry else {
            clearItems()
            resetPagination()
            loadedEntryKey = nil
            errorMessage = String(localized: "当前书源没有可用的\(currentDiscoverMode.title)项。")
            return
        }

        if let source = selectedSource {
            let nextKey = DiscoverLoadKey(sourceAlias: source.alias, entry: firstEntry)
            if previousLoadedKey == nextKey, loadingEntryKey == nil {
                loadedEntryKey = nextKey
                return
            }
            loadedEntryKey = nil
        }

        clearItems()
        resetPagination()
        await loadEntry(firstEntry, allowAutoFallback: false)
    }

    enum ExploreNavigation {
        case search(query: String, sourceID: String?)
        case login(StoredSource)
    }

    /// 用户操作了一个发现控件：写入所选值、执行脚本动作；脚本要求刷新时重新解析菜单并重载当前分类。
    func performExploreControl(_ item: ExploreMenuItem, value: String?, textValues: [String: String]) async
        -> ExploreNavigation? {
        guard let source = selectedSource, !isRunningExploreControl else { return nil }
        isRunningExploreControl = true
        defer { isRunningExploreControl = false }
        exploreControlNotice = nil

        let outcome = await discoverEntryResolver.runExploreAction(for: source, item: item, value: value, textValues: textValues)
        guard !Task.isCancelled, selectedSource?.alias == source.alias else { return nil }
        exploreInfo = outcome.infoMap
        if let message = outcome.errorMessage {
            let sanitized = SourceUserFacingMessage.sanitize(
                message,
                fallback: String(localized: "操作执行失败，请稍后重试。")
            )
            exploreControlNotice = String(localized: "执行失败：\(sanitized)")
        }
        if outcome.refreshRequested {
            await retryCurrentEntry()
            // 刷新后若书单已显示同一错误提示，避免顶部通知栏与错误页重复显示。
            if items.isEmpty, errorMessage != nil {
                exploreControlNotice = nil
            }
        }
        guard !Task.isCancelled, selectedSource?.alias == source.alias else { return nil }
        if outcome.loginRequested { return .login(source) }
        guard let search = outcome.search else { return nil }
        let requested = search.scope.trimmingCharacters(in: .whitespacesAndNewlines)
        if requested.isEmpty { return .search(query: search.keyword, sourceID: nil) }
        // Legado single-source scopes use “name::URL”. Resolve the URL against enabled local sources.
        func matches(_ key: String) -> Bool {
            !key.isEmpty && (requested == key || requested.hasSuffix("::" + key))
        }
        if matches(source.alias) || matches(source.bookSourceUrl) || matches(source.source.legadoSource?.bookSourceUrl ?? "") {
            return .search(query: search.keyword, sourceID: source.alias)
        }
        let summaries = try? await sourceRepository.fetchSummaries()
        guard !Task.isCancelled, selectedSource?.alias == source.alias else { return nil }
        if let target = summaries?.first(where: { $0.isEnabled && (matches($0.sourceURL) || matches($0.alias)) }) {
            return .search(query: search.keyword, sourceID: target.alias)
        }
        exploreControlNotice = String(localized: "找不到书源指定的搜索范围")
        return nil
    }

    func clearExploreControlNotice() {
        exploreControlNotice = nil
    }

    /// 重新执行书源的发现脚本再加载当前分类。书源设置（模式、平台、线路等）保存在源变量里，
    /// 只重载书单不会让 `tab=听书` 之类的新分类生效；下拉刷新和关闭登录/设置面板时走这里。
    func refreshCurrentSource() async {
        // 下拉刷新松手时系统可能取消 refreshable 的父 Task；放到独立 Task 执行，
        // 避免中途被取消导致书籍列表仍停留在旧缓存。
        let refreshTask = Task { @MainActor [weak self] in
            await self?.retryCurrentEntry()
        }
        await refreshTask.value
    }

    func retryCurrentEntry() async {
        guard let source = selectedSource else {
            await loadIfNeeded()
            return
        }
        pendingAuthChangedAliases.remove(source.alias)
        failedLoginFormTransitionsBySource.removeValue(forKey: source.alias)
        if settingsRoundTripBaseline?.source.alias == source.alias {
            settingsRoundTripBaseline = nil
        }
        if authSheetBaseline?.source.alias == source.alias {
            authSheetBaseline = nil
        }
        let token = UUID()
        activeLoadToken = token
        activeBookWorldTask?.cancel()
        activeBookWorldTask = nil
        isLoadingMore = false
        loadingEntryKey = nil
        loadedEntryKey = nil
        activeRequestKey = nil
        bookWorldCache.removeAll()
        cancelMirrorRevalidations()
        mirrorBackedLoadKey = nil
        mirrorNotice = nil
        onInvalidateResponseCache?(source)
        // 手动刷新按“重新加载”处理：旧页镜像作废，刷新失败时不拿旧镜像兜底。
        await mirrorCoordinator.removeAll(sourceAlias: source.alias)
        guard activeLoadToken == token else { return }
        isLoading = true
        errorMessage = nil
        defer {
            if activeLoadToken == token { isLoading = false }
        }
        // Explicit retry must be able to recover a source whose last category
        // was hidden. loadIfNeeded cannot proceed when selectedEntry is nil.
        hiddenEmptyEntryTimesBySource[source.alias] = nil
        persistHiddenEmptyEntryTimes()
        structuralFailureCountsBySource[source.alias] = 0
        let previous = selectedEntry
        // iOS 16.0–16.3 TaskLocal.withValue 崩溃（详见 SourcePipelineAdmission.withPermit 注释）。
        // 老系统跳过 bypassRead 标记：发现页刷新走默认缓存策略，功能降级不崩。
        let runReload: () async -> Void = { [self] in
            let refreshed = await applySource(
                source, preferredGroup: currentDiscoverMode.filterGroup,
                preferredLabel: previous?.label, retainingEntriesOnFailure: true, expectedLoadToken: token
            )
            guard refreshed, !Task.isCancelled, activeLoadToken == token,
                  selectedSource?.alias == source.alias else { return }
            curatedReloadRevision &+= 1
            guard let defaultEntry = selectedEntry else {
                errorMessage = errorMessage ?? String(localized: "当前书源没有可浏览分类，请更新规则或尝试其他书源。")
                return
            }
            let entry: DiscoverFilterEntry
            if let previous, let refreshedChoice = activeEntries.first(where: {
                $0.actionKey == previous.actionKey && $0.filterKey == previous.filterKey
                    && $0.filterValue == previous.filterValue && $0.label == previous.label
            }) {
                entry = preservingFilters(from: previous, for: refreshedChoice)
            } else {
                entry = defaultEntry
            }
            await loadEntry(entry, allowAutoFallback: false, autoAdvanceFromEmpty: false)
        }
        if #available(iOS 17.0, *) {
            await XBSRequestCacheContext.$bypassRead.withValue(true) {
                await runReload()
            }
        } else {
            await runReload()
        }
    }

    func tryOtherSourceForCurrentEntry() async {
        guard let entry = selectedEntry else {
            await loadIfNeeded()
            return
        }
        let token = UUID()
        activeLoadToken = token
        activeBookWorldTask?.cancel()
        activeBookWorldTask = nil
        loadingEntryKey = nil
        loadedEntryKey = nil
        activeRequestKey = nil
        bookWorldCache.removeAll()
        cancelMirrorRevalidations()
        mirrorBackedLoadKey = nil
        mirrorNotice = nil
        if let source = selectedSource {
            await mirrorCoordinator.removeAll(sourceAlias: source.alias)
            guard activeLoadToken == token else { return }
        }
        await loadEntry(entry, allowAutoFallback: true, autoAdvanceFromEmpty: false)
    }

    func loadEntry(
        _ entry: DiscoverFilterEntry,
        allowAutoFallback: Bool = false,
        autoAdvanceFromEmpty: Bool = true
    ) async {
        guard !Task.isCancelled else { return }
        guard let source = selectedSource else { return }
        let sourceAlias = source.alias
        guard !isHiddenEmptyEntry(entry, sourceAlias: sourceAlias) else { return }
        let loadKey = DiscoverLoadKey(sourceAlias: sourceAlias, entry: entry)
        let requestKey = DiscoverBookWorldRequestKey(sourceAlias: sourceAlias, entry: entry, pageIndex: 1)
        if loadedEntryKey == loadKey, loadingEntryKey == nil {
            return
        }
        if loadingEntryKey == loadKey {
            return
        }
        cancelDeferredCancellationReset()
        mirrorBackedLoadKey = nil
        mirrorNotice = nil

        let token = UUID()
        activeLoadToken = token
        // The new first page owns pagination state, including a cache hit. The old
        // loadMore defer deliberately cannot clear state after its token is replaced.
        activeBookWorldTask?.cancel()
        activeBookWorldTask = nil
        isLoadingMore = false
        loadingEntryKey = loadKey
        // The visible list is about to be replaced. If this request is
        // cancelled, an older entry must not prevent loading on re-entry.
        loadedEntryKey = nil
        let entryMode = entry.group.mode
        if let filters = sourceActionEntries[entry.actionKey] {
            if selectedEntry?.actionKey != entry.actionKey { activeEntries = filters }
        } else if let entryMode, currentDiscoverMode != entryMode {
            activeEntries = entryMode == .category ? categoryEntries : rankingEntries
        }
        if let entryMode {
            currentDiscoverMode = entryMode
        }
        selectedEntry = entry
        if sourceActionEntries[entry.actionKey] != nil {
            var keys = userDefaults.dictionary(forKey: StorageKey.preferredActionKeysBySource) as? [String: String] ?? [:]
            keys[sourceAlias] = entry.actionKey
            userDefaults.set(keys, forKey: StorageKey.preferredActionKeysBySource)
        }
        bookListIdentity = requestKey.listIdentity
        activeRequestKey = requestKey
        persistPreferredEntryLabel(entry.label, for: sourceAlias)
        persistPreferredMode(entryMode)
        isLoading = true
        errorMessage = nil
        defer {
            if activeLoadToken == token {
                if loadingEntryKey == loadKey {
                    loadingEntryKey = nil
                }
                activeBookWorldTask = nil
                isLoading = false
            }
        }

        // Explicit selections may clear a structural fuse. Claim the load before
        // awaiting the reset so a newer tab or source selection supersedes it.
        if !autoAdvanceFromEmpty {
            await fetchSourceBookWorldUseCase.resetStructuralFuse(sourceAlias: sourceAlias)
            guard !Task.isCancelled, activeLoadToken == token, selectedSource?.alias == sourceAlias else { return }
        }

        if let cachedOutput = bookWorldCache.output(for: requestKey) {
            applyFirstPageOutput(
                cachedOutput,
                entry: entry,
                loadKey: loadKey,
                wasCached: true,
                startedAt: nil
            )
            loadingEntryKey = nil
            activeBookWorldTask = nil
            isLoading = false
            if cachedOutput.items.isEmpty {
                let nextEntry = replacementEntryAfterEmptyOutput(
                    cachedOutput,
                    sourceAlias: sourceAlias,
                    entry: entry
                )
                if autoAdvanceFromEmpty, let nextEntry {
                    await loadEntry(
                        nextEntry,
                        allowAutoFallback: allowAutoFallback,
                        autoAdvanceFromEmpty: false
                    )
                }
            }
            return
        }

        // 香色源超过 24 小时（或本机刚重启、内存缓存还没命中）时先看旧页镜像：
        // 镜像过期就原样上屏，同时后台拉新结果比对；没过期则走普通加载。
        if let mirror = await loadMirror(for: requestKey, source: source) {
            guard !Task.isCancelled, activeLoadToken == token,
                  selectedSource?.alias == sourceAlias, activeRequestKey == requestKey else {
                return
            }
            if mirrorCoordinator.isExpired(mirror) {
                applyMirror(mirror, loadKey: loadKey)
                scheduleMirrorRevalidation(
                    for: requestKey,
                    entry: entry,
                    source: source,
                    loadKey: loadKey,
                    loadToken: token
                )
                return
            }
        }

        clearItems()
        resetPagination()
        latestLoadHint = nil
        let startedAt = Date()

        do {
            activeBookWorldTask?.cancel()
            let cacheGeneration = bookWorldCache.generation
            let actionOverride = entryActionOverrides[entry.id]
            let task = Task {
                try await self.executeCoalescedBookWorld(
                    requestKey: requestKey,
                    sourceAlias: source.alias,
                    entry: entry,
                    actionOverride: actionOverride,
                    pageIndex: 1,
                    allowAutoFallback: allowAutoFallback,
                    priority: .interactive,
                    cacheGeneration: cacheGeneration
                )
            }
            activeBookWorldTask = task
            let output = try await task.value
            // 请求已经算完：即使界面已转去别处（外层 .task 被取消、用户切到别的分类/书源），
            // 结果对这个 requestKey 仍然有效。先入缓存，切回来直接命中，不再重发请求并重解析；
            // 缓存若在请求期间被作废（规则变化、重试）则不写。界面应用仍走下面的 token 守卫。
            bookWorldCache.store(output, for: requestKey, ifGeneration: cacheGeneration)
            await recordMirrorAfterFreshOutput(output, for: requestKey, source: source)
            try Task.checkCancellation()
            guard activeLoadToken == token,
                  selectedSource?.alias == sourceAlias,
                  activeRequestKey == requestKey
            else {
                return
            }
            applyFirstPageOutput(
                output,
                entry: entry,
                loadKey: loadKey,
                wasCached: false,
                startedAt: startedAt
            )
            if output.items.isEmpty {
                let nextEntry = replacementEntryAfterEmptyOutput(
                    output,
                    sourceAlias: sourceAlias,
                    entry: entry
                )
                if autoAdvanceFromEmpty, let nextEntry {
                    await loadEntry(
                        nextEntry,
                        allowAutoFallback: allowAutoFallback,
                        autoAdvanceFromEmpty: false
                    )
                }
            }
        } catch is CancellationError {
            return
        } catch {
            guard activeLoadToken == token,
                  selectedSource?.alias == sourceAlias,
                  activeRequestKey == requestKey
            else {
                return
            }
            // 请求失败时若还有该书源的旧页镜像，先保留旧列表并轻提示，不把页面清成错误页。
            if let mirror = await loadMirror(for: requestKey, source: source) {
                guard !Task.isCancelled, activeLoadToken == token,
                      selectedSource?.alias == sourceAlias, activeRequestKey == requestKey else {
                    return
                }
                applyMirror(mirror, loadKey: loadKey)
                mirrorNotice = String(localized: "当前显示的是缓存内容，更新失败，下拉可刷新。")
                return
            }
            clearItems()
            resetPagination()
            fallbackTrace = []
            sourceResolution = DiscoverSourceResolution(
                originalSource: source.alias,
                activeSource: source.alias,
                fallbackApplied: false
            )
            loadedEntryKey = nil
            errorMessage = stageMessage(from: error)
            appLogger?.log(
                "discover entry load failed: sourceID=\(source.alias) entry=\(entry.label) error=\(error.localizedDescription)",
                category: .source,
                level: .error
            )
        }
    }

    /// 同一 discover 操作下的多维筛选要累积用户选择；切换书源或操作仍由
    /// 普通 loadEntry 处理，因此不会把旧书源/旧分类的筛选带入新请求。
    func loadFilterEntry(
        _ entry: DiscoverFilterEntry,
        allowAutoFallback: Bool = false,
        autoAdvanceFromEmpty: Bool = false
    ) async {
        let combinedEntry = selectedEntry.map { preservingFilters(from: $0, for: entry) } ?? entry
        await loadEntry(
            combinedEntry,
            allowAutoFallback: allowAutoFallback,
            autoAdvanceFromEmpty: autoAdvanceFromEmpty
        )
    }

    private func preservingFilters(from previous: DiscoverFilterEntry, for entry: DiscoverFilterEntry) -> DiscoverFilterEntry {
        guard previous.actionKey == entry.actionKey,
              (previous.group == entry.group || sourceActionEntries[entry.actionKey] != nil),
              let selectedKey = entry.filterKey, let selectedValue = entry.filterValue else { return entry }
        var filters = entry.additionalFilters
        // Only keep dimensions still offered by the source. Generic request aliases
        // are rebuilt from the selected option unless they are explicit dimensions.
        for option in activeEntries where option.actionKey == entry.actionKey {
            guard let key = option.filterKey, let value = previous.additionalFilters[key],
                  option.filterValue == value else { continue }
            filters[key] = value
        }
        filters[selectedKey] = selectedValue

        return DiscoverFilterEntry(
            id: entry.id,
            label: entry.label,
            actionKey: entry.actionKey,
            filterKey: entry.filterKey,
            filterValue: entry.filterValue,
            group: entry.group,
            additionalFilters: filters,
            metricKey: entry.metricKey,
            localSort: entry.localSort,
            candidateLimit: entry.candidateLimit,
            metricNote: entry.metricNote
        )
    }

    func loadMoreIfNeeded(currentItem item: SearchBookItem) async {
        guard item.id == items.last?.id else { return }
        await loadMore()
    }

    func loadMore() async {
        guard !Task.isCancelled else { return }
        guard !isLoading else { return }
        guard !isLoadingMore else { return }
        guard canLoadMore else { return }
        guard let source = selectedSource, let entry = selectedEntry else { return }
        cancelDeferredCancellationReset()

        let token = activeLoadToken
        let selectedSourceAlias = source.alias
        let requestSourceAlias = sourceResolution?.fallbackApplied == true
            ? sourceResolution?.activeSource ?? source.alias
            : source.alias
        let nextPage = currentPage + 1
        let requestKey = DiscoverBookWorldRequestKey(
            sourceAlias: requestSourceAlias,
            entry: entry,
            pageIndex: nextPage
        )

        if let cachedOutput = bookWorldCache.output(for: requestKey) {
            appendPageOutput(cachedOutput, pageIndex: nextPage, wasCached: true, startedAt: nil)
            return
        }

        isLoadingMore = true
        activeRequestKey = requestKey
        let startedAt = Date()
        defer {
            if activeLoadToken == token {
                activeBookWorldTask = nil
                isLoadingMore = false
            }
        }

        do {
            activeBookWorldTask?.cancel()
            let cacheGeneration = bookWorldCache.generation
            let actionOverride = sourceResolution?.fallbackApplied == true ? nil : entryActionOverrides[entry.id]
            let task = Task {
                try await self.executeCoalescedBookWorld(
                    requestKey: requestKey,
                    sourceAlias: requestSourceAlias,
                    entry: entry,
                    actionOverride: actionOverride,
                    pageIndex: nextPage,
                    allowAutoFallback: false,
                    priority: .interactive,
                    cacheGeneration: cacheGeneration
                )
            }
            activeBookWorldTask = task
            let output = try await task.value
            // 同 loadEntry：翻页请求算完就入缓存（缓存未被作废时），界面应用仍走守卫。
            bookWorldCache.store(output, for: requestKey, ifGeneration: cacheGeneration)
            try Task.checkCancellation()
            guard activeLoadToken == token, selectedSource?.alias == selectedSourceAlias else {
                return
            }

            guard activeRequestKey == requestKey else {
                return
            }
            appendPageOutput(output, pageIndex: nextPage, wasCached: false, startedAt: startedAt)
        } catch is CancellationError {
            return
        } catch {
            guard activeLoadToken == token,
                  selectedSource?.alias == selectedSourceAlias,
                  activeRequestKey == requestKey
            else {
                return
            }
            canLoadMore = false
        }
    }

    /// 灯下发现页（精选横排、分类卡、榜单、列表页）用：按入口取一页书，不改动发现页当前选中的
    /// 入口和列表；结果与 loadEntry / loadMore 共用缓存，切回来直接命中。
    func page(of entry: DiscoverFilterEntry, pageIndex: Int = 1,
              priority: BookWorldRequestPriority = .interactive) async throws -> DiscoverEntryPage {
        guard let source = selectedSource else { return DiscoverEntryPage(items: [], canLoadMore: false) }
        let requestKey = DiscoverBookWorldRequestKey(sourceAlias: source.alias, entry: entry, pageIndex: pageIndex)
        let output: FetchSourceBookWorldOutput
        if let cached = bookWorldCache.output(for: requestKey) {
            output = cached
        } else {
            // 同 loadEntry：超过 24 小时的香色源入口先给旧页镜像，后台校验有变化再重载。
            if let mirror = await loadMirror(for: requestKey, source: source),
               mirrorCoordinator.isExpired(mirror) {
                guard !Task.isCancelled, selectedSource?.alias == source.alias else { throw CancellationError() }
                scheduleMirrorRevalidation(for: requestKey, entry: entry, source: source, loadKey: nil, loadToken: nil)
                return DiscoverEntryPage(items: mirror.items, canLoadMore: mirror.canLoadMore)
            }
            let cacheGeneration = bookWorldCache.generation
            do {
                output = try await executeCoalescedBookWorld(
                    requestKey: requestKey,
                    sourceAlias: source.alias,
                    entry: entry,
                    actionOverride: entryActionOverrides[entry.id],
                    pageIndex: pageIndex,
                    allowAutoFallback: false,
                    priority: priority,
                    cacheGeneration: cacheGeneration
                )
            } catch {
                if error is CancellationError { throw error }
                guard !Task.isCancelled else { throw CancellationError() }
                if let mirror = await loadMirror(for: requestKey, source: source) {
                    guard !Task.isCancelled, selectedSource?.alias == source.alias else { throw CancellationError() }
                    return DiscoverEntryPage(items: mirror.items, canLoadMore: mirror.canLoadMore)
                }
                throw error
            }
            bookWorldCache.store(output, for: requestKey, ifGeneration: cacheGeneration)
            await recordMirrorAfterFreshOutput(output, for: requestKey, source: source)
        }
        try Task.checkCancellation()
        return DiscoverEntryPage(items: output.items, canLoadMore: canLoadMore(after: output))
    }

    private func executeCoalescedBookWorld(
        requestKey: DiscoverBookWorldRequestKey,
        sourceAlias: String,
        entry: DiscoverFilterEntry,
        actionOverride: NormalizedSourceAction?,
        pageIndex: Int,
        allowAutoFallback: Bool,
        priority: BookWorldRequestPriority,
        cacheGeneration: Int
    ) async throws -> FetchSourceBookWorldOutput {
        let coalesceKey = "\(cacheGeneration)|\(requestKey.listIdentity)|page=\(requestKey.pageIndex)|fallback=\(allowAutoFallback ? 1 : 0)|override=\(actionOverride != nil ? 1 : 0)"
        let useCase = fetchSourceBookWorldUseCase
        let sharedRequests = inFlightBookWorldRequests
        return try await sharedRequests.value(for: coalesceKey) {
            try await useCase.execute(
                sourceAlias: sourceAlias,
                category: entry.actionKey,
                filterKey: entry.filterKey,
                filterValue: entry.filterValue,
                extraFilters: entry.additionalFilters,
                preferredGroup: entry.group,
                actionOverride: actionOverride,
                pageIndex: pageIndex,
                allowAutoFallback: allowAutoFallback,
                priority: priority
            )
        }
    }

    var sourceHintText: String? {
        guard let sourceResolution, sourceResolution.fallbackApplied else {
            return nil
        }
        return String(localized: "当前书源不可用，已自动切到 \(sourceResolution.activeSource)。")
    }

    /// 发现页「数据」按需读取作品详情里的统计值（含喜欢数、观看量等），不写阅读相关的运行时缓存。
    func fetchBookStatistics(for item: SearchBookItem) async -> [String: String]? {
        guard let fetchBookDetailUseCase,
              let source = selectedSource,
              item.sourceID == source.alias else { return nil }
        do {
            let (detail, _) = try await fetchBookDetailUseCase.execute(
                sourceID: source.alias,
                detailURL: item.detailUrl,
                book: [:],
                persistsRuntimeState: false
            )
            guard !Task.isCancelled, selectedSource?.alias == source.alias else { return nil }
            return detail.statistics
        } catch {
            return nil
        }
    }

    // MARK: - 发现页旧页镜像（香色源）

    func clearMirrorNotice() {
        mirrorNotice = nil
    }

    /// 镜像匹配用的两组指纹：规则（rawJSON）与登录态 / 源变量 / 发现设置。
    /// 仅因与镜像存储共用而放开读取，测试据此构造过期镜像。
    func mirrorFingerprints(for source: StoredSource) -> (rule: String, auth: String) {
        let settings = runtimeSettingsSnapshot(for: source)
        let authParts = [
            settings.sourceVariableDigest.base64EncodedString(),
            settings.authLoginInfoDigest.base64EncodedString(),
            settings.fallbackLoginInfoDigest.base64EncodedString(),
            settings.loginHeaderDigest.base64EncodedString(),
            settings.exploreInfoDigest.base64EncodedString(),
            settings.xbsScriptSharingGrant ?? "",
            settings.xbsReadingPreferencesGrant ?? "",
            settings.xbsCopyCacheSignature ?? ""
        ].joined(separator: "|")
        return (Self.sha256Hex(source.rawJSON), Self.sha256Hex(authParts))
    }

    private static func sha256Hex(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    /// 读旧页镜像；只镜像第一页，且只对香色源生效。
    private func loadMirror(
        for requestKey: DiscoverBookWorldRequestKey,
        source: StoredSource
    ) async -> DiscoverPageMirror? {
        guard DiscoverPageMirrorCoordinator.supports(source), requestKey.pageIndex == 1 else { return nil }
        return await mirrorCoordinator.mirror(
            for: requestKey,
            source: source,
            fingerprints: mirrorFingerprints(for: source)
        )
    }

    /// 正常请求成功后记下/更新镜像。
    private func recordMirrorAfterFreshOutput(
        _ output: FetchSourceBookWorldOutput,
        for requestKey: DiscoverBookWorldRequestKey,
        source: StoredSource
    ) async {
        guard DiscoverPageMirrorCoordinator.supports(source), requestKey.pageIndex == 1 else { return }
        await mirrorCoordinator.recordFreshOutput(
            output,
            for: requestKey,
            source: source,
            fingerprints: mirrorFingerprints(for: source)
        )
    }

    /// 把旧页镜像按“已缓存的首屏”上屏；后台校验成功前都算未校验状态，回到页面时会继续校验。
    private func applyMirror(_ mirror: DiscoverPageMirror, loadKey: DiscoverLoadKey) {
        replaceItems(with: mirror.items)
        currentPage = 1
        canLoadMore = mirror.canLoadMore
        sourceResolution = mirror.sourceResolution
        fallbackTrace = mirror.fallbackTrace
        loadedEntryKey = loadKey
        mirrorBackedLoadKey = loadKey
        latestLoadHint = nil
        errorMessage = nil
    }

    private func scheduleMirrorRevalidation(
        for requestKey: DiscoverBookWorldRequestKey,
        entry: DiscoverFilterEntry,
        source: StoredSource,
        loadKey: DiscoverLoadKey?,
        loadToken: UUID?
    ) {
        guard DiscoverPageMirrorCoordinator.supports(source), requestKey.pageIndex == 1 else { return }
        let request = DiscoverPageMirrorCoordinator.RevalidationRequest(
            requestKey: requestKey,
            entry: entry,
            source: source,
            actionOverride: entryActionOverrides[entry.id],
            fingerprints: mirrorFingerprints(for: source)
        )
        let cacheGeneration = bookWorldCache.generation
        mirrorCoordinator.scheduleRevalidation(
            request: request,
            isStillActive: { [weak self] in self?.selectedSource?.alias == source.alias },
            onRevalidated: { [weak self] output, diff in
                self?.applyMirrorRevalidation(
                    output,
                    diff: diff,
                    requestKey: requestKey,
                    entry: entry,
                    loadKey: loadKey,
                    loadToken: loadToken,
                    cacheGeneration: cacheGeneration
                )
            },
            onFailed: { [weak self] in
                self?.handleMirrorRevalidationFailure(source: source, loadKey: loadKey, loadToken: loadToken)
            }
        )
    }

    /// 后台校验拿到可用的新结果（镜像已刷新）后：写入内存缓存，按差异与当前停留位置决定是否替换界面。
    private func applyMirrorRevalidation(
        _ output: FetchSourceBookWorldOutput,
        diff: DiscoverPageDiff,
        requestKey: DiscoverBookWorldRequestKey,
        entry: DiscoverFilterEntry,
        loadKey: DiscoverLoadKey?,
        loadToken: UUID?,
        cacheGeneration: Int
    ) {
        bookWorldCache.store(output, for: requestKey, ifGeneration: cacheGeneration)
        if !diff.isEmpty {
            // 精选 / 分类卡 / 榜单：重载 key 变化后各行重取，直接命中刚写入的新结果。
            curatedReloadRevision &+= 1
        }
        if let loadKey, let loadToken {
            guard activeLoadToken == loadToken,
                  selectedEntry?.id == entry.id,
                  loadedEntryKey == loadKey else {
                return
            }
            if mirrorBackedLoadKey == loadKey {
                mirrorBackedLoadKey = nil
            }
            guard !diff.isEmpty else { return }
            if currentPage == 1, !isLoadingMore {
                applyFirstPageOutput(output, entry: entry, loadKey: loadKey, wasCached: false, startedAt: nil)
                mirrorNotice = nil
            } else {
                mirrorNotice = String(localized: "发现页有新内容，下拉刷新查看。")
            }
        } else {
            guard !diff.isEmpty else { return }
            // 校验由精选行发起、但经典列表也停在同一入口时，一并换上，避免列表还停在旧页。
            let listKey = DiscoverLoadKey(sourceAlias: requestKey.sourceAlias, entry: entry)
            if loadedEntryKey == listKey, mirrorBackedLoadKey == listKey,
               activeRequestKey == requestKey, currentPage == 1, !isLoadingMore {
                applyFirstPageOutput(output, entry: entry, loadKey: listKey, wasCached: false, startedAt: nil)
                mirrorNotice = nil
            }
        }
    }

    private func handleMirrorRevalidationFailure(
        source: StoredSource,
        loadKey: DiscoverLoadKey?,
        loadToken: UUID?
    ) {
        guard let loadKey, let loadToken,
              activeLoadToken == loadToken,
              selectedSource?.alias == source.alias,
              loadedEntryKey == loadKey,
              mirrorBackedLoadKey == loadKey else {
            return
        }
        mirrorNotice = String(localized: "当前显示的是缓存内容，更新失败，下拉可刷新。")
    }

    private func cancelMirrorRevalidations() {
        mirrorCoordinator.cancelAll()
    }

    /// 回到发现页时，若当前列表还是未校验的旧页镜像，继续后台校验（离开页面时该任务被取消过）。
    private func resumeMirrorRevalidationIfNeeded() {
        guard let loadKey = mirrorBackedLoadKey,
              loadKey == loadedEntryKey,
              let source = selectedSource,
              source.alias == loadKey.sourceAlias,
              DiscoverPageMirrorCoordinator.supports(source),
              let entry = selectedEntry,
              entry.id == loadKey.entryID,
              entry.additionalFilters == loadKey.filters else {
            return
        }
        let requestKey = DiscoverBookWorldRequestKey(sourceAlias: source.alias, entry: entry, pageIndex: 1)
        guard !mirrorCoordinator.hasRevalidation(for: requestKey) else { return }
        scheduleMirrorRevalidation(
            for: requestKey,
            entry: entry,
            source: source,
            loadKey: loadKey,
            loadToken: activeLoadToken
        )
    }

    @discardableResult
    private func applySource(
        _ source: StoredSource, preferredGroup: DiscoverFilterGroup?, preferredLabel: String?,
        retainingEntriesOnFailure: Bool = false, expectedLoadToken: UUID? = nil
    ) async -> Bool {
        let selectionToken = UUID()
        sourceSelectionToken = selectionToken
        selectedSource = source
        let resolvedEntries = await discoverEntryResolver.entries(for: source).orderedLikeXiangse(source)
        let controls = await discoverEntryResolver.menuItems(for: source).filter { $0.kind != .category }
        let info = await discoverEntryResolver.infoMap(for: source)
        let failure = resolvedEntries.isEmpty ? await discoverEntryResolver.failureMessage(for: source) : nil
        guard !Task.isCancelled, sourceSelectionToken == selectionToken, selectedSource?.alias == source.alias,
              expectedLoadToken.map({ $0 == activeLoadToken }) ?? true else { return false }
        if retainingEntriesOnFailure, resolvedMenuSourceAlias == source.alias, let failure,
           !allEntries.isEmpty {
            errorMessage = failure
            refreshVisibleEntries(preferredGroup: preferredGroup, preferredLabel: preferredLabel)
            return false
        }
        entryActionOverrides = resolvedEntries.reduce(into: [String: NormalizedSourceAction]()) { partial, resolved in
            partial[resolved.entry.id] = resolved.action
        }
        exploreControls = controls
        exploreInfo = info
        allEntries = resolvedEntries.map(\.entry)
        resolvedMenuSourceAlias = source.alias
        if !allEntries.isEmpty {
            SourceTaxonomyStore.shared.recordStaticTitles(
                alias: source.alias,
                fingerprint: FetchChapterListUseCase.ruleFingerprint(source),
                titles: allEntries.map(\.label),
                sourceType: source.normalized.sourceType
            )
        }
        refreshVisibleEntries(preferredGroup: preferredGroup, preferredLabel: preferredLabel)
        if let failure { errorMessage = failure }
        return true
    }

    private func refreshVisibleEntries(
        preferredGroup: DiscoverFilterGroup?,
        preferredLabel: String?
    ) {
        pruneExpiredHiddenEmptyEntriesIfNeeded()
        let hiddenEntryIDs: Set<String>
        if let sourceAlias = selectedSource?.alias,
           let hiddenEntryTimes = hiddenEmptyEntryTimesBySource[sourceAlias] {
            hiddenEntryIDs = Set(hiddenEntryTimes.keys)
        } else {
            hiddenEntryIDs = []
        }
        let visibleEntries = allEntries.filter { !hiddenEntryIDs.contains($0.id) }
        categoryEntries = visibleEntries.filter { $0.group == .category }
        rankingEntries = visibleEntries.filter { $0.group == .ranking }
        dataEntries = visibleEntries.filter { $0.group == .data }
        hiddenEmptyEntryCount = hiddenEntryIDs.count
        // 经典发现页只处理分类/榜单；「数据」入口仅在精选的独立标签展示。
        let classicEntries = visibleEntries.filter { $0.group != .data }

        if let sourceAlias = selectedSource?.alias,
           SourceRuntimeEngine.isNativeXiangse(selectedSource?.normalized.ruleEngine),
           classicEntries.contains(where: { !$0.additionalFilters.isEmpty }) {
            var seen = Set<String>()
            let tabs = classicEntries.filter { seen.insert($0.actionKey).inserted }
            // The canonical category/ranking pair already uses localized mode tabs.
            if tabs.count > 1, !seen.isSubset(of: ["category", "ranking"]), let first = tabs.first {
                sourceActionTabs = tabs
                sourceActionEntries = Dictionary(grouping: classicEntries, by: \.actionKey)
                let restoredKeys = userDefaults.dictionary(forKey: StorageKey.preferredActionKeysBySource)
                let preferredAction = selectedEntry?.actionKey ?? (restoredKeys?[sourceAlias] as? String)
                let action = preferredAction.flatMap { sourceActionEntries[$0] }
                    ?? preferredLabel.flatMap { label in
                        classicEntries.first(where: { $0.label == label }).flatMap { sourceActionEntries[$0.actionKey] }
                    }
                    ?? sourceActionEntries[first.actionKey] ?? []
                activeEntries = action
                let label = preferredLabel ?? selectedEntry?.label
                selectedEntry = action.first(where: { $0.label == label }) ?? action.first
                currentDiscoverMode = selectedEntry?.group.mode ?? .category
                return
            }
        }
        sourceActionTabs = []
        sourceActionEntries = [:]

        if let preferredGroup, let mode = preferredGroup.mode {
            currentDiscoverMode = mode
        } else {
            currentDiscoverMode = categoryEntries.isEmpty ? .ranking : .category
        }

        activeEntries = currentDiscoverMode == .category ? categoryEntries : rankingEntries
        if activeEntries.isEmpty {
            activeEntries = currentDiscoverMode == .category ? rankingEntries : categoryEntries
            currentDiscoverMode = currentDiscoverMode == .category ? .ranking : .category
        }

        if let preferredLabel {
            selectedEntry = activeEntries.first(where: { $0.label == preferredLabel }) ?? activeEntries.first
        } else if let previousEntry = selectedEntry {
            selectedEntry = activeEntries.first(where: { $0.id == previousEntry.id }) ?? activeEntries.first
        } else {
            selectedEntry = activeEntries.first
        }
    }

    private static func deduplicatedDiscoverSources(_ sources: [SourceSummary]) -> [SourceSummary] {
        var seen = Set<String>()
        var result: [SourceSummary] = []
        for source in sources {
            let key = source.alias
            guard seen.insert(key).inserted else { continue }
            result.append(source)
        }
        return result
    }

    private func persistPreferredSourceAlias(_ alias: String?) {
        userDefaults.set(alias, forKey: StorageKey.preferredSourceAlias)
    }

    var currentSearchSourceID: String? {
        selectedSource?.alias ?? restorePreferredSourceAlias()
    }

    private func restorePreferredSourceAlias() -> String? {
        userDefaults.string(forKey: StorageKey.preferredSourceAlias)
    }

    private func persistPreferredMode(_ mode: DiscoverMode?) {
        userDefaults.set(mode?.rawValue, forKey: StorageKey.preferredMode)
    }

    private func restorePreferredMode() -> DiscoverMode? {
        guard let rawValue = userDefaults.string(forKey: StorageKey.preferredMode) else {
            return nil
        }
        return DiscoverMode(rawValue: rawValue)
    }

    private func persistPreferredEntryLabel(_ label: String?, for sourceAlias: String?) {
        guard let sourceAlias else {
            userDefaults.set(label, forKey: StorageKey.preferredEntryLabel)
            return
        }
        var labelsBySource = userDefaults.dictionary(forKey: StorageKey.preferredEntryLabelsBySource) as? [String: String] ?? [:]
        labelsBySource[sourceAlias] = label
        userDefaults.set(labelsBySource, forKey: StorageKey.preferredEntryLabelsBySource)
    }

    private func restorePreferredEntryLabel(for sourceAlias: String) -> String? {
        if let labelsBySource = userDefaults.dictionary(forKey: StorageKey.preferredEntryLabelsBySource) as? [String: String],
           let label = labelsBySource[sourceAlias] {
            return label
        }
        return nil
    }

    private func stageMessage(from error: Error) -> String {
        let message = SourceUserFacingMessage.sanitize(
            error.localizedDescription,
            fallback: String(localized: "加载失败，请稍后重试。")
        )
        if message.contains("自动切换后仍失败") {
            return message
        }
        if message.contains("URL 无效") || message.contains("HTTP") {
            return String(localized: "书源请求失败：\(message)")
        }
        if message.contains("解析规则不匹配") {
            return String(localized: "内容解析失败：\(message)")
        }
        return message
    }

    private func resetPagination() {
        currentPage = 1
        canLoadMore = false
        isLoadingMore = false
    }

    private func cancelDeferredCancellationReset() {
        deferredCancellationTask?.cancel()
        deferredCancellationTask = nil
    }

    private func applyFirstPageOutput(
        _ output: FetchSourceBookWorldOutput,
        entry: DiscoverFilterEntry,
        loadKey: DiscoverLoadKey,
        wasCached: Bool,
        startedAt: Date?
    ) {
        replaceItems(with: output.items)
        currentPage = 1
        canLoadMore = canLoadMore(after: output)
        sourceResolution = output.sourceResolution
        fallbackTrace = output.fallbackTrace
        loadedEntryKey = loadKey
        latestLoadHint = nil

        if items.isEmpty {
            errorMessage = emptyMessage(for: output.bookWorldParseDiagnostics)
        } else {
            structuralFailureCountsBySource[output.activeSourceAlias] = 0
        }
    }

    private func replacementEntryAfterEmptyOutput(
        _ output: FetchSourceBookWorldOutput,
        sourceAlias: String,
        entry: DiscoverFilterEntry
    ) -> DiscoverFilterEntry? {
        let catalogEntry = activeEntries.first(where: { $0.id == entry.id })
        let isFilteredCombination = catalogEntry.map { $0.additionalFilters != entry.additionalFilters } ?? false
        guard output.bookWorldParseDiagnostics?.shouldPersistHideEmptyEntry == true,
              !isFilteredCombination else {
            return replacementEntryAfterUnhiddenEmptyOutput(
                output,
                sourceAlias: sourceAlias,
                entry: entry
            )
        }
        _ = hideEmptyEntry(sourceAlias: sourceAlias, entry: entry)
        refreshVisibleEntries(preferredGroup: entry.group, preferredLabel: nil)
        if let replacement = selectedEntry, replacement.id != entry.id {
            errorMessage = nil
            latestLoadHint = nil
            persistPreferredEntryLabel(replacement.label, for: sourceAlias)
            return replacement
        }

        clearItems()
        resetPagination()
        loadedEntryKey = nil
        errorMessage = String(localized: "当前书源的可用分类均为空或规则失效，请切换书源或更新规则。")
        latestLoadHint = nil
        return nil
    }

    private func replacementEntryAfterUnhiddenEmptyOutput(
        _ output: FetchSourceBookWorldOutput,
        sourceAlias: String,
        entry: DiscoverFilterEntry
    ) -> DiscoverFilterEntry? {
        let diagnostics = output.bookWorldParseDiagnostics
        errorMessage = emptyMessage(for: diagnostics)

        guard diagnostics?.isStructuralFailure == true else {
            latestLoadHint = nil
            return nil
        }

        let failureCount = (structuralFailureCountsBySource[sourceAlias] ?? 0) + 1
        structuralFailureCountsBySource[sourceAlias] = failureCount
        guard failureCount < structuralFailureAutoProbeLimit else {
            latestLoadHint = nil
            return nil
        }

        guard let replacement = nextEntry(after: entry) else {
            latestLoadHint = nil
            return nil
        }
        latestLoadHint = nil
        return replacement
    }

    private func nextEntry(after entry: DiscoverFilterEntry) -> DiscoverFilterEntry? {
        guard let index = activeEntries.firstIndex(where: { $0.id == entry.id }) else {
            return nil
        }
        let nextIndex = activeEntries.index(after: index)
        guard nextIndex < activeEntries.endIndex else {
            return nil
        }
        return activeEntries[nextIndex]
    }

    @discardableResult
    private func hideEmptyEntry(sourceAlias: String, entry: DiscoverFilterEntry) -> Bool {
        var hiddenEntryTimes = hiddenEmptyEntryTimesBySource[sourceAlias] ?? [:]
        let inserted = hiddenEntryTimes[entry.id] == nil
        hiddenEntryTimes[entry.id] = Date()
        hiddenEmptyEntryTimesBySource[sourceAlias] = hiddenEntryTimes
        hiddenEmptyEntryCount = hiddenEntryTimes.count
        persistHiddenEmptyEntryTimes()
        return inserted
    }

    private func isHiddenEmptyEntry(_ entry: DiscoverFilterEntry, sourceAlias: String) -> Bool {
        pruneExpiredHiddenEmptyEntriesIfNeeded()
        return hiddenEmptyEntryTimesBySource[sourceAlias]?[entry.id] != nil
    }

    private func pruneExpiredHiddenEmptyEntriesIfNeeded(now: Date = Date()) {
        var didChange = false
        for (sourceAlias, entryTimes) in hiddenEmptyEntryTimesBySource {
            let filtered = entryTimes.filter { now.timeIntervalSince($0.value) <= hiddenEmptyEntryTTL }
            if filtered.count != entryTimes.count {
                hiddenEmptyEntryTimesBySource[sourceAlias] = filtered.isEmpty ? nil : filtered
                didChange = true
            }
        }
        if didChange {
            persistHiddenEmptyEntryTimes()
        }
    }

    private func persistHiddenEmptyEntryTimes() {
        let payload = hiddenEmptyEntryTimesBySource.reduce(into: [String: [String: TimeInterval]]()) { partial, pair in
            let entries = pair.value.reduce(into: [String: TimeInterval]()) { entryPartial, entryPair in
                entryPartial[entryPair.key] = entryPair.value.timeIntervalSince1970
            }
            if !entries.isEmpty {
                partial[pair.key] = entries
            }
        }
        userDefaults.set(payload, forKey: StorageKey.hiddenEmptyEntryTimestampsBySource)
    }

    private static func restoreHiddenEmptyEntryTimes(from userDefaults: UserDefaults) -> [String: [String: Date]] {
        guard let raw = userDefaults.dictionary(forKey: StorageKey.hiddenEmptyEntryTimestampsBySource) as? [String: [String: TimeInterval]] else {
            return [:]
        }
        return raw.reduce(into: [String: [String: Date]]()) { partial, pair in
            let entries = pair.value.reduce(into: [String: Date]()) { entryPartial, entryPair in
                entryPartial[entryPair.key] = Date(timeIntervalSince1970: entryPair.value)
            }
            if !entries.isEmpty {
                partial[pair.key] = entries
            }
        }
    }

    private func appendPageOutput(
        _ output: FetchSourceBookWorldOutput,
        pageIndex: Int,
        wasCached: Bool,
        startedAt: Date?
    ) {
        let appended = itemIndex.appendDeduplicated(output.items)
        if appended.isEmpty {
            currentPage = pageIndex
            canLoadMore = canLoadMore(after: output)
            sourceResolution = output.sourceResolution
            fallbackTrace = output.fallbackTrace
            latestLoadHint = nil
            return
        }

        items.append(contentsOf: appended)
        currentPage = pageIndex
        canLoadMore = canLoadMore(after: output)
        sourceResolution = output.sourceResolution
        fallbackTrace = output.fallbackTrace
        latestLoadHint = nil
    }

    private func canLoadMore(after output: FetchSourceBookWorldOutput) -> Bool {
        DiscoverPageMirrorCoordinator.canLoadMore(after: output)
    }

    private func clearItems() {
        items = []
        itemIndex.reset()
    }

    /// First page: duplicates inside the page are dropped, first occurrence wins.
    private func replaceItems(with candidateItems: [SearchBookItem]) {
        items = itemIndex.replace(with: candidateItems)
    }

    private func emptyMessage(for diagnostics: BookWorldParseDiagnostics?) -> String {
        switch diagnostics?.parseFailureKind {
        case .invalidXPathPredicate, .jsonRuleMismatch, .unsupportedRule:
            return String(localized: "当前分类内容解析失败，请更新书源规则或尝试其他书源。")
        case .apiRejected:
            return String(localized: "分类接口返回失败，请重试或检查登录与验证状态。")
        case .emptyNodes:
            return String(localized: "当前分类暂未获取到书籍，可能是页面结构变化或规则不匹配。")
        case .weakFallbackOnly:
            return String(localized: "当前分类暂无有效内容，请切换分类或尝试其他书源。")
        case .emptyConfirmed, nil:
            return String(localized: "该分类暂无书籍。")
        }
    }
}

private extension DiscoverMode {
    var filterGroup: DiscoverFilterGroup {
        switch self {
        case .category:
            return .category
        case .ranking:
            return .ranking
        }
    }
}

/// 纯分类/榜单入口在经典发现页的展示分组；「数据」入口没有经典模式，返回 nil。
extension DiscoverFilterGroup {
    var mode: DiscoverMode? {
        switch self {
        case .category:
            return .category
        case .ranking:
            return .ranking
        case .data:
            return nil
        }
    }
}

extension DiscoverViewModel: MemoryPressureReleasable {
    public func releaseCachesUnderPressure() {
        bookWorldCache.removeAll()
    }
}

/// 某个发现入口的一页书。
struct DiscoverEntryPage: Equatable {
    let items: [SearchBookItem]
    let canLoadMore: Bool
}
