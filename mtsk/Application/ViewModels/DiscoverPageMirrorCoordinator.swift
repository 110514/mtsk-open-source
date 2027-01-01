//
//  DiscoverPageMirrorCoordinator.swift
//  mtsk
//
//  香色源发现页“旧页镜像”的编排：读取/保存快照、按规则与登录态指纹失效、
//  后台校验的去重与取消、新旧差异计算。界面状态（提示文案、是否仍停在某个入口/第一页）
//  仍由 `DiscoverViewModel` 持有，通过回调决定是否替换列表。
//

import Foundation

@MainActor
final class DiscoverPageMirrorCoordinator {
    /// 一次后台校验需要的上下文；指纹由 ViewModel 按书源运行时设置算好传入。
    struct RevalidationRequest {
        let requestKey: DiscoverBookWorldRequestKey
        let entry: DiscoverFilterEntry
        let source: StoredSource
        let actionOverride: NormalizedSourceAction?
        let fingerprints: (rule: String, auth: String)
    }

    private let store: DiscoverPageMirrorStore
    private let expiry: TimeInterval
    private let freshOutputProvider: (RevalidationRequest) async throws -> FetchSourceBookWorldOutput
    private var revalidationTasks: [String: (id: UUID, task: Task<Void, Never>)] = [:]

    init(
        store: DiscoverPageMirrorStore = .shared,
        expiry: TimeInterval = 24 * 60 * 60,
        freshOutputProvider: @escaping (RevalidationRequest) async throws -> FetchSourceBookWorldOutput
    ) {
        self.store = store
        self.expiry = expiry
        self.freshOutputProvider = freshOutputProvider
    }

    /// 只对原生香色源启用旧页镜像：它们默认有 24 小时的 `bookWorld` 盘缓存；
    /// 普通 Legado 书源 / 漫画源保持原样（5 分钟内存缓存）。
    static func supports(_ source: StoredSource) -> Bool {
        SourceRuntimeEngine.isNativeXiangse(source.normalized.ruleEngine)
    }

    static func canLoadMore(after output: FetchSourceBookWorldOutput) -> Bool {
        LegadoListPaginationPolicy.canContinue(
            rawItemCount: output.items.count,
            blocksAutomaticPagination: output.bookWorldParseDiagnostics?.blocksAutomaticPagination == true
        )
    }

    func isExpired(_ mirror: DiscoverPageMirror, now: Date = Date()) -> Bool {
        mirror.isExpired(at: now, ttl: expiry)
    }

    /// 读旧页镜像；只镜像第一页，且只对香色源生效。
    func mirror(
        for requestKey: DiscoverBookWorldRequestKey,
        source: StoredSource,
        fingerprints: (rule: String, auth: String)
    ) async -> DiscoverPageMirror? {
        guard Self.supports(source), requestKey.pageIndex == 1 else { return nil }
        return await store.mirror(
            identity: requestKey.mirrorIdentity,
            sourceAlias: source.alias,
            ruleFingerprint: fingerprints.rule,
            authFingerprint: fingerprints.auth
        )
    }

    /// 正常请求成功后记下/更新镜像。内容没变时不改 `savedAt`：香色盘缓存命中拿到的还是同一份
    /// 旧数据，不能让它把 24 小时窗口不断往后推。
    func recordFreshOutput(
        _ output: FetchSourceBookWorldOutput,
        for requestKey: DiscoverBookWorldRequestKey,
        source: StoredSource,
        fingerprints: (rule: String, auth: String)
    ) async {
        guard Self.supports(source),
              requestKey.pageIndex == 1,
              !output.sourceResolution.fallbackApplied,
              !output.items.isEmpty else {
            return
        }
        let identity = requestKey.mirrorIdentity
        if let existing = await store.mirror(
            identity: identity,
            sourceAlias: source.alias,
            ruleFingerprint: fingerprints.rule,
            authFingerprint: fingerprints.auth
        ), DiscoverPageMirrorDiff.compare(old: existing.items, new: output.items).isEmpty {
            return
        }
        await store.save(
            makeMirror(output, identity: identity, source: source, fingerprints: fingerprints, savedAt: Date())
        )
    }

    func hasRevalidation(for requestKey: DiscoverBookWorldRequestKey) -> Bool {
        revalidationTasks[requestKey.mirrorIdentity] != nil
    }

    /// 后台拉新结果做差异比对（同一 requestKey 只跑一个任务）。
    /// - `isStillActive`: 每次写快照/回调前检查用户是否还停在目标书源，避免切源后旧结果干扰。
    /// - `onRevalidated`: 拿到可用的新结果（非空、非自动换源）并已刷新镜像后回调 `(输出, 差异)`；
    ///   差异为空表示校验通过、界面无需更新。
    /// - `onFailed`: 请求失败且未被取消、仍处于活跃状态时回调。
    func scheduleRevalidation(
        request: RevalidationRequest,
        isStillActive: @escaping @MainActor () -> Bool,
        onRevalidated: @escaping @MainActor (FetchSourceBookWorldOutput, DiscoverPageDiff) -> Void,
        onFailed: @escaping @MainActor () -> Void
    ) {
        guard Self.supports(request.source), request.requestKey.pageIndex == 1 else { return }
        let taskKey = request.requestKey.mirrorIdentity
        guard revalidationTasks[taskKey] == nil else { return }
        let taskID = UUID()
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let output = try await self.fetchFreshOutput(request)
                await self.finish(
                    output,
                    request: request,
                    taskKey: taskKey,
                    taskID: taskID,
                    isStillActive: isStillActive,
                    onRevalidated: onRevalidated
                )
            } catch {
                self.finishFailure(
                    taskKey: taskKey,
                    taskID: taskID,
                    isStillActive: isStillActive,
                    onFailed: onFailed
                )
            }
        }
        revalidationTasks[taskKey] = (id: taskID, task: task)
    }

    func cancelAll() {
        for entry in revalidationTasks.values {
            entry.task.cancel()
        }
        revalidationTasks.removeAll()
    }

    func removeAll(sourceAlias: String) async {
        await store.removeAll(sourceAlias: sourceAlias)
    }

    /// 后台校验强制走网络：跳过香色盘缓存的旧响应（网络成功后写回新结果）。
    private func fetchFreshOutput(_ request: RevalidationRequest) async throws -> FetchSourceBookWorldOutput {
        let provider = freshOutputProvider
        return try await XBSRequestCacheContext.withBypassRead {
            try await provider(request)
        }
    }

    private func finish(
        _ output: FetchSourceBookWorldOutput,
        request: RevalidationRequest,
        taskKey: String,
        taskID: UUID,
        isStillActive: @escaping @MainActor () -> Bool,
        onRevalidated: @escaping @MainActor (FetchSourceBookWorldOutput, DiscoverPageDiff) -> Void
    ) async {
        clearTask(taskKey, taskID)
        // 空结果或自动切换后的结果不覆盖旧页镜像：前者可能是临时解析失败，后者不属于这个书源。
        guard !Task.isCancelled,
              isStillActive(),
              Self.supports(request.source),
              !output.items.isEmpty,
              !output.sourceResolution.fallbackApplied else {
            return
        }
        let identity = request.requestKey.mirrorIdentity
        let fingerprints = request.fingerprints
        let previousItems = await store.mirror(
            identity: identity,
            sourceAlias: request.source.alias,
            ruleFingerprint: fingerprints.rule,
            authFingerprint: fingerprints.auth
        )?.items ?? []
        guard !Task.isCancelled, isStillActive() else { return }
        let diff = DiscoverPageMirrorDiff.compare(old: previousItems, new: output.items)
        await store.save(
            makeMirror(output, identity: identity, source: request.source, fingerprints: fingerprints, savedAt: Date())
        )
        guard !Task.isCancelled, isStillActive() else { return }
        onRevalidated(output, diff)
    }

    private func finishFailure(
        taskKey: String,
        taskID: UUID,
        isStillActive: @escaping @MainActor () -> Bool,
        onFailed: @escaping @MainActor () -> Void
    ) {
        clearTask(taskKey, taskID)
        guard !Task.isCancelled, isStillActive() else { return }
        onFailed()
    }

    private func clearTask(_ taskKey: String, _ taskID: UUID) {
        if revalidationTasks[taskKey]?.id == taskID {
            revalidationTasks[taskKey] = nil
        }
    }

    private func makeMirror(
        _ output: FetchSourceBookWorldOutput,
        identity: String,
        source: StoredSource,
        fingerprints: (rule: String, auth: String),
        savedAt: Date
    ) -> DiscoverPageMirror {
        DiscoverPageMirror(
            identity: identity,
            sourceAlias: source.alias,
            ruleFingerprint: fingerprints.rule,
            authFingerprint: fingerprints.auth,
            savedAt: savedAt,
            items: output.items,
            canLoadMore: Self.canLoadMore(after: output),
            fallbackTrace: output.fallbackTrace
        )
    }
}
