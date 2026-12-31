//
//  SiteManagerReplicaView.swift
//  mtsk
//
//  Created by Codex on 2026/4/18.
//

import SwiftUI
import UniformTypeIdentifiers
import UIKit

struct SiteManagerReplicaView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @EnvironmentObject private var container: DependencyContainer
    @ObservedObject var viewModel: SourceLibraryViewModel

    @State private var filterState: SiteReplicaStateFilter = .all
    @State private var filterFormat: SiteReplicaFormatFilter = .all
    @State private var searchText = ""
    @State private var appliedSearchText = ""
    @State private var projectionCache = SiteManagerProjectionCache()
    @State private var isImportMenuPresented = false
    @State private var isLocalFilePickerPresented = false
    @State private var isURLImportPresented = false
    @State private var isQRScannerPresented = false
    @State private var hasClipboardURLHint = false
    @State private var dismissedClipboardBanner = false
    @State private var dismissedHealthBanner = false
    @State private var importURLText = ""
    @State private var isImportPreviewPresented = false
    @State private var isEditingList = false
    /// 手动排序态：与批量编辑互斥，只在未筛选时进入（见 SourceManualOrderPolicy）。
    @State private var isSortingList = false
    @State private var selectedSourceIDs: Set<String> = []
    @State private var toastMessage: String?
    @State private var toastTask: Task<Void, Never>?
    @State private var suppressedNoticeID: String?
    @State private var exportDocument: SourceExportDocument?
    /// 还没弹出保存的导出文件（选了两种书源时有两个，一个接一个弹）。
    @State private var exportQueue: [SourceExportFile] = []
    /// 选中的书源里有香色书源：先问导出成 `.xbs` 还是 JSON。
    @State private var xiangseExportCandidates: [SourceSummary]?
    @State private var isSourceExporterPresented = false
    @State private var deleteConfirmation: SiteDeleteConfirmation?
    @State private var selectedDetailSource: StoredSource?
    @State private var isCheckSheetPresented = false
    @State private var isSourceDebuggerPresented = false
    @State private var isDisableSearchFailingConfirmPresented = false
    @State private var isDisableRedundantMirrorsConfirmPresented = false
    @State private var filterGroup: SiteReplicaGroupFilter = .all
    @State private var smartFilter: SiteReplicaSmartFilter = .all
    @AppStorage(SiteManagerSortMode.storageKey) private var sortModeRaw: String = SiteManagerSortMode.manual.rawValue
    @State private var dirtyGroupCleanupPlan: [SourceLibraryViewModel.DirtyGroupCleanupItem] = []
    @State private var isDirtyGroupCleanupConfirmPresented = false
    @State private var isFilterSheetPresented = false
    @State private var isGroupManagerPresented = false
    @State private var isGroupEditPresented = false
    /// 当前正在批量设置分组的书源；详情页单源编辑走它自己的 sheet。
    @State private var groupEditTargets: [SourceSummary] = []
    /// 每次打开分组弹层换一个标识，保证弹层内勾选/新建草稿状态不沿用上一次。
    @State private var groupEditorSessionID = UUID()
    /// 本次停留在本页期间新导入的书源：分区内置顶下方第一项 + 绿色「新增」标签，退出页面即丢弃。
    @State private var newImportAliases: Set<String> = []
    /// 右侧悬浮索引栏点按后的滚动目标。
    @State private var tableScrollRequest: SiteManagerTableScrollRequest?
    @State private var pinnedTopIDs: Set<String> = {
        let saved = UserDefaults.standard.stringArray(forKey: "site_manager_pinned_top_ids") ?? []
        return Set(saved)
    }()

    var body: some View {
        let snapshot = listSnapshot
        let visibleSelected = visibleSelectedSources(in: snapshot.filteredSources)
        let visibleSelectedCount = visibleSelected.count
        let indexEntries = Self.indexEntries(for: snapshot.sections)
        let showsIndexBar = !isEditingList && !isSortingList && indexEntries.count > 1

        ZStack(alignment: .bottom) {
            // iOS 16 上 ignoresSafeArea 铺底叠在根 GeometryReader 内会形成 AttributeGraph 布局环，
            // iOS 17+ 全屏铺底；iOS 16 只铺安全区内底色，避免与根容器形成布局依赖环。
            if #available(iOS 17.0, *) {
                InkPaper.groupedCanvas
                    .ignoresSafeArea()
            } else {
                InkPaper.groupedCanvas
            }

            VStack(spacing: 0) {
                // 宽屏上过滤栏与列表一起限制宽度并居中；手机上无变化。
                VStack(spacing: 0) {
                    if hasClipboardURLHint && !dismissedClipboardBanner {
                        inlineNoticeBanner(
                            icon: "link.badge.plus",
                            message: "检测到剪贴板有链接，点击一键导入书源",
                            primaryTitle: "导入",
                            primaryAction: importFromClipboard,
                            onDismiss: dismissClipboardHint
                        )
                    } else if !isEditingList && !isSortingList && !dismissedHealthBanner {
                        sourceHealthBanner
                    }

                    SiteManagerFilterPanel(
                        filterState: $filterState,
                        filterFormat: $filterFormat,
                        filterGroup: $filterGroup,
                        smartFilter: $smartFilter,
                        sortMode: sortMode,
                        searchText: $searchText,
                        isEditingList: isEditingList,
                        selectedCount: visibleSelectedCount,
                        onOpenFilterSheet: { isFilterSheetPresented = true },
                        onOpenGroupManager: { isGroupManagerPresented = true },
                        onSelectQualitySort: selectQualitySort,
                        onSelectManualSort: selectManualSort
                    )
                    // 排序态锁定筛选/搜索：子集拖动会让全局编号无定义。
                    .disabled(isSortingList)

                    // 提示条放进列表上方的布局流里，不再压在最底部遮挡书源行。
                    if toastMessage == nil, let notice = viewModel.notice, notice.id != suppressedNoticeID {
                        AppNoticeView(notice: notice)
                            .padding(.horizontal, AppSpacing.standard)
                            .padding(.vertical, AppSpacing.xSmall)
                            .transition(.opacity)
                    }

                    if snapshot.displayedSiteCount == 0 {
                        emptySourceState
                    } else {
                        ZStack(alignment: .trailing) {
                            SiteManagerTableView(
                                sections: snapshot.sections,
                                isEditingList: isEditingList,
                                isSortingList: isSortingList,
                                selectedSourceIDs: Set(visibleSelected.map(\.id)),
                                pinnedTopIDs: pinnedTopIDs,
                                newlyImportedAliases: newImportAliases,
                                rowMeta: snapshot.rowMeta,
                                reservesIndexSpace: showsIndexBar || isSortingList,
                                scrollRequest: tableScrollRequest,
                                bottomPadding: siteListBottomPadding,
                                onTap: { summary in
                                    Task { selectedDetailSource = await viewModel.loadSource(summary) }
                                },
                                onToggleEnabled: { source in
                                    Task { await viewModel.setSourcesEnabled([source], enabled: !source.isEnabled) }
                                },
                                onEdit: { source in
                                    enterEdit(source)
                                },
                                onCheck: { source in
                                    Task { await viewModel.checkSource(source) }
                                },
                                onSetGroups: { source in
                                    openGroupEditor(for: source)
                                },
                                onToggleTop: { source in
                                    toggleToTop(for: source)
                                },
                                onShare: { source in
                                    exportSources([source])
                                },
                                onDelete: { source in
                                    requestDelete(sources: [source], title: "删除站点")
                                },
                                onToggleSelection: { source in
                                    toggleSelection(for: source)
                                },
                                onMove: { sectionIDs in
                                    viewModel.applyManualOrder(flattenedAliases: sectionIDs.flatMap { $0 })
                                }
                            )
                            // 索引小字独立悬浮在列表上层，不被表头底色垫片遮挡。
                            if showsIndexBar {
                                SiteManagerIndexBar(entries: indexEntries) { section in
                                    tableScrollRequest = SiteManagerTableScrollRequest(section: section)
                                }
                                .padding(.trailing, 2)
                            }
                        }
                    }
                }
                .appReadableListWidth()
            }
            // 撑满整屏并顶部对齐：空列表时内容高度不足，ZStack(alignment: .bottom)
            // 会把整个 VStack 压到屏幕下半部分，顶栏跑到屏幕中间。
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .onAppear { presentExternalImportPreviewIfPending() }
            .onChangeCompat(of: viewModel.isExternalImportPreviewPending) { _ in presentExternalImportPreviewIfPending() }
            // 观察 sourcesRevision 而非 sourceGroups：把最后一个未分组书源分进已有分组时
            // 分组名列表不变，只有列表数据变了，观察分组名会漏掉这种情况。
            .onChangeCompat(of: viewModel.sourcesRevision) { _ in
                switch filterGroup {
                case .group(let name) where !viewModel.sourceGroups.contains(name):
                    // 清理到空的分组（批量或详情页编辑、删除成员等任何路径）不能继续留在筛选里。
                    filterGroup = .all
                case .ungrouped where !viewModel.hasUngroupedSources:
                    // 筛「未分组」时把最后的未分组书源分完组或删掉，同样收回，不留空筛选。
                    filterGroup = .all
                default:
                    break
                }
            }
            .sheet(isPresented: importPreviewPresentation) {
                if let preview = viewModel.importPreview {
                    SourceImportPreviewSheet(
                        preview: preview,
                        isImporting: viewModel.isImporting,
                        onCancel: {
                            viewModel.cancelImportPreview()
                            isImportPreviewPresented = false
                        },
                        onImport: { selectedAliases in
                            Task {
                                let existingAliases = Set(viewModel.sources.map(\.alias))
                                await viewModel.confirmImportPreview(selectedAliases: selectedAliases)
                                newImportAliases.formUnion(Set(viewModel.sources.map(\.alias)).subtracting(existingAliases))
                                if viewModel.importPreview == nil { isImportPreviewPresented = false }
                                showToast(viewModel.notice?.message ?? "导入已完成")
                            }
                        }
                    )
                }
            }
            .sheet(item: $selectedDetailSource) { source in
                CompatibleNavigationRoot {
                    SourceDetailView(
                        viewModel: viewModel.makeSourceDetailViewModel(source: source),
                        library: viewModel
                    )
                        .toolbar {
                            ToolbarItem(placement: .navigationBarLeading) {
                                Button("关闭") {
                                    selectedDetailSource = nil
                                }
                            }
                        }
                }
            }

            .sheet(isPresented: $isFilterSheetPresented) {
                SiteManagerFilterSheet(
                    filterGroup: $filterGroup,
                    filterFormat: $filterFormat,
                    smartFilter: $smartFilter,
                    availableGroups: viewModel.sourceGroups,
                    groupCounts: viewModel.sourceGroupCounts,
                    hasUngroupedSources: viewModel.hasUngroupedSources,
                    formatCounts: snapshot.formatCounts,
                    libraryFormatCounts: snapshot.libraryFormatCounts,
                    matchedCount: snapshot.displayedSiteCount
                )
            }
            .sheet(isPresented: $isGroupManagerPresented) {
                SiteManagerGroupManagerSheet(
                    viewModel: viewModel,
                    filterGroup: $filterGroup,
                    onRenameGroup: { oldName, newName in
                        let wasFilteringOld = (filterGroup == .group(oldName))
                        let error = await viewModel.renameSourceGroup(from: oldName, to: newName)
                        if error == nil, wasFilteringOld {
                            filterGroup = .group(newName)
                        }
                        return error
                    },
                    onDeletedGroup: { removed in
                        if filterGroup == .group(removed) {
                            filterGroup = .all
                        }
                    },
                    onRequestCleanupDirtyGroups: {
                        presentAfterSheetDismissal { requestDirtyGroupCleanup() }
                    }
                )
            }
            .sheet(isPresented: $isCheckSheetPresented) {
                SiteCheckSheet(viewModel: viewModel, targets: currentCheckTargets)
            }
            .sheet(isPresented: $isSourceDebuggerPresented) {
                CompatibleNavigationRoot {
                    SourceDebuggerSettingsPage(container: container, library: viewModel)
                        .toolbar {
                            ToolbarItem(placement: .navigationBarLeading) {
                                Button("关闭") {
                                    isSourceDebuggerPresented = false
                                }
                            }
                        }
                }
            }

            if isEditingList {
                VStack(spacing: AppSpacing.small) {
                    SiteListBatchActionBar(
                        selectedCount: visibleSelectedCount,
                        totalCount: snapshot.filteredSources.count,
                        enableCount: visibleSelected.reduce(0) { $0 + ($1.isEnabled ? 0 : 1) },
                        disableCount: visibleSelected.filter(\.isEnabled).count,
                        isChecking: viewModel.isCheckingSources,
                        checkProgress: viewModel.isCheckingSources ? viewModel.sourceCheckProgress : nil,
                        onDone: {
                            exitEditingMode()
                        },
                        onSelectAll: { selectAllFilteredSources() },
                        onClearSelection: { clearSelectedSources() },
                        onEnable: { setEnabledForCurrentTargets(true) },
                        onDisable: { setEnabledForCurrentTargets(false) },
                        onGroups: { openGroupEditorForSelection() },
                        onDelete: { requestDeleteSelectedSources() },
                        onExport: { exportActionTargets() },
                        onFlip: { invertFilteredSourceSelection() },
                        onCheck: { checkActionTargets() },
                        onInvert: { invertEnabledForTargets() }
                    )
                }
                .padding(.horizontal, 10)
                .padding(.bottom, 14)
                .transition(.appMoveFade(edge: .bottom))
            }

            if isSortingList {
                HStack(spacing: 12) {
                    Text("拖动右侧手柄调整顺序，分区内排序")
                        .appFont(size: 13, weight: .medium)
                        .foregroundStyle(InkPaper.ink)
                    Spacer(minLength: 4)
                    Button("完成") {
                        withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
                            isSortingList = false
                        }
                    }
                    .appFont(size: 14, weight: .semibold)
                    .foregroundStyle(InkPaper.accent)
                    .accessibilityIdentifier("source.sort.done")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
                .background(InkPaper.accentSoft)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                .padding(.horizontal, 10)
                .padding(.bottom, 14)
                .transition(.appMoveFade(edge: .bottom))
            }

            if let toastMessage {
                VStack {
                    Spacer()
                    AppToastBanner(message: toastMessage)
                        .padding(.bottom, 26)
                }
                .allowsHitTesting(false)
                .transition(.opacity)
            }
        }
        .animation(AppMotion.overlay(reduceMotion: reduceMotion), value: isEditingList)
        .animation(AppMotion.overlay(reduceMotion: reduceMotion), value: isSortingList)
        .animation(AppMotion.overlay(reduceMotion: reduceMotion), value: viewModel.sourceCheckProgress != nil)
        .hidesNavigationBarCompat(
            false,
            allowsBackGesture: true,
            backButtonAccessibilityIdentifier: SiteManagerNavigationTitle.backButtonAccessibilityIdentifier
        )
        .navigationBarTitleDisplayMode(.inline)
        .immersiveNavigationBarCompat()
        .toolbar {
            ToolbarItem(placement: .principal) {
                SiteManagerNavigationTitle(
                    totalCount: snapshot.displayedSiteCount,
                    // 与 totalCount 同一范围（当前搜索 / 启用筛选后的结果），不会出现「共 2 个 · 已启用 169」。
                    enabledCount: snapshot.filteredSources.reduce(0) { $0 + ($1.isEnabled ? 1 : 0) }
                )
            }
            ToolbarItemGroup(placement: .navigationBarTrailing) {
                SiteManagerImportToolbarButton(
                    onScanQRCode: { isQRScannerPresented = true },
                    onClipboardImport: { importFromClipboard() },
                    onURLImport: { isURLImportPresented = true },
                    onLocalFileImport: { isLocalFilePickerPresented = true }
                )
                .disabled(isSortingList)
                Menu {
                    siteMoreMenuContent(
                        filteredSources: snapshot.filteredSources,
                        visibleSelected: visibleSelected
                    )
                } label: {
                    // 新版顶栏的图标都是无衬线描边图标，带圈的 ellipsis 在旁边显得是另一套。
                    Image(systemName: AppSkinLayout.active.siteManager.isInk ? "ellipsis" : "ellipsis.circle")
                }
                .accessibilityLabel("更多")
                .accessibilityIdentifier("source.more.button")
            }
        }
        .confirmationDialog(
            "导入书源",
            isPresented: $isImportMenuPresented,
            titleVisibility: .visible
        ) {
            SiteManagerImportMenuContent(
                onScanQRCode: { isQRScannerPresented = true },
                onClipboardImport: { importFromClipboard() },
                onURLImport: { isURLImportPresented = true },
                onLocalFileImport: { isLocalFilePickerPresented = true }
            )
            Button("取消", role: .cancel) {}
        } message: {
            Text("支持香色 (.xbs) 与阅读 (.json) 书源直链、二维码扫描或本地文件导入。")
        }
        .confirmationDialog(
            "禁用搜索屡次失败的站点",
            isPresented: $isDisableSearchFailingConfirmPresented,
            titleVisibility: .visible
        ) {
            Button("禁用 \(viewModel.enabledSearchFailingSources.count) 个站点", role: .destructive) {
                Task {
                    await viewModel.disableSearchFailingSources()
                    showToast(viewModel.notice?.message ?? "已禁用")
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(disableSearchFailingMessage)
        }
        .confirmationDialog(
            "整理重复站点",
            isPresented: $isDisableRedundantMirrorsConfirmPresented,
            titleVisibility: .visible
        ) {
            Button("每组保留一个，禁用 \(viewModel.redundantMirrorSources.count) 个", role: .destructive) {
                Task {
                    await viewModel.disableRedundantMirrorSources()
                    showToast(viewModel.notice?.message ?? "已禁用")
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(disableRedundantMirrorsMessage)
        }
        .confirmationDialog(
            "清理分组符号",
            isPresented: $isDirtyGroupCleanupConfirmPresented,
            titleVisibility: .visible
        ) {
            Button("清理 \(dirtyGroupCleanupPlan.count) 个书源的分组符号") {
                let plan = dirtyGroupCleanupPlan
                Task {
                    let count = await viewModel.applyDirtyGroupCleanup(plan)
                    showToast("已清理 \(count) 个书源的分组符号")
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(dirtyGroupCleanupMessage)
        }
        .sheet(isPresented: $isQRScannerPresented) {
            SourceQRCodeScannerSheet { scannedText in
                Task {
                    showToast("正在解析二维码书源…")
                    guard let parsed = await viewModel.importFromScannedText(scannedText) else { return }
                    if parsed {
                        presentImportPreviewAfterModalDismissal()
                        showToast("已解析，请确认导入")
                    } else {
                        showToast(viewModel.notice?.message ?? "二维码书源解析失败")
                    }
                }
            }
        }
        .onAppear {
            probeClipboardForURL()
            viewModel.refreshTaxonomyInBackground()
        }
        .sheet(isPresented: $isLocalFilePickerPresented) {
            LocalDocumentImportPicker(
                allowedContentTypes: supportedImportTypes,
                allowsMultipleSelection: true,
                onPick: { result in
                    isLocalFilePickerPresented = false
                    switch result {
                    case .success(let urls):
                        guard !urls.isEmpty else { return }
                        Task {
                            guard let parsed = await viewModel.previewFileImports(at: urls) else { return }
                            if parsed {
                                presentImportPreviewAfterModalDismissal()
                                showToast("已解析，请确认导入")
                            } else {
                                showToast(viewModel.notice?.message ?? "导入失败")
                            }
                        }
                    case .failure(let error):
                        showToast(error.localizedDescription)
                    }
                },
                onCancel: {
                    isLocalFilePickerPresented = false
                }
            )
        }
        .sheet(isPresented: $isURLImportPresented) {
            SourceURLImportSheet(
                urlText: $importURLText,
                isImporting: viewModel.isImporting,
                onCancel: {
                    isURLImportPresented = false
                },
                onImport: {
                    Task {
                        guard let parsed = await viewModel.importFromURL(importURLText) else { return }
                        if parsed {
                            isURLImportPresented = false
                            presentImportPreviewAfterModalDismissal()
                            showToast("已解析，请确认导入")
                        } else {
                            showToast(viewModel.notice?.message ?? "URL 导入失败")
                        }
                    }
                }
            )
        }
        .sheet(isPresented: $isGroupEditPresented) {
            SourceGroupEditSheet(
                availableGroups: viewModel.sourceGroups,
                initialSelected: SourceGroupTags.commonTags(among: groupEditTargets.map(\.group)),
                targetCount: groupEditTargets.count,
                onCancel: {
                    isGroupEditPresented = false
                },
                onConfirm: { tags in
                    isGroupEditPresented = false
                    let targets = groupEditTargets
                    Task {
                        await viewModel.setSourceGroups(targets, groups: tags)
                        showToast(viewModel.notice?.message ?? "分组已更新")
                    }
                }
            )
            // 每次打开都重建弹层状态，避免上一次的勾选/新建草稿串到下一次。
            .id(groupEditorSessionID)
        }
        .fileExporter(
            isPresented: $isSourceExporterPresented,
            document: exportDocument,
            contentType: exportDocument?.contentType ?? .json,
            defaultFilename: exportDocument?.suggestedFilename ?? "book-sources.json"
        ) { result in
            switch result {
            case .success:
                if exportQueue.isEmpty {
                    showToast("书源已导出")
                } else {
                    // 下一个文件（另一种格式），等这个保存面板收起再弹。
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { presentNextExport() }
                }
            case .failure(let error):
                exportQueue.removeAll()
                showToast("导出失败：\(error.localizedDescription)")
            }
            exportDocument = nil
        }
        .confirmationDialog(
            xiangseExportTitle,
            isPresented: Binding(get: { xiangseExportCandidates != nil }, set: { if !$0 { xiangseExportCandidates = nil } }),
            titleVisibility: .visible
        ) {
            Button("香色 .xbs（推荐，可直接用香色或本 App 打开）") {
                if let sources = xiangseExportCandidates { startExport(sources, xiangseFormat: .xbs) }
                xiangseExportCandidates = nil
            }
            Button("JSON（不加密，便于编辑）") {
                if let sources = xiangseExportCandidates { startExport(sources, xiangseFormat: .json) }
                xiangseExportCandidates = nil
            }
            Button("取消", role: .cancel) { xiangseExportCandidates = nil }
        } message: {
            Text(xiangseExportMessage)
        }
        .alert(item: $deleteConfirmation) { request in
            Alert(
                title: Text(request.title),
                message: Text(request.message),
                primaryButton: .destructive(Text("删除")) {
                    performDelete(ids: request.sourceIDs)
                },
                secondaryButton: .cancel(Text("取消"))
            )
        }
        .onChangeCompat(of: viewModel.notice?.id) { newID in
            if newID == nil || newID != suppressedNoticeID {
                suppressedNoticeID = nil
            }
        }
        .task { await viewModel.loadSources() }
        .task(id: searchText) {
            let query = searchText
            if !query.isEmpty {
                do { try await Task.sleep(nanoseconds: 250_000_000) }
                catch { return }
            }
            guard !Task.isCancelled else { return }
            appliedSearchText = query
        }
        .pageLifecycleLog("SiteManagerReplicaView") {
            "filter=\(filterState.rawValue) displayed=\(snapshot.displayedSiteCount) sources=\(viewModel.sources.count) editing=\(isEditingList)"
        }
    }

    private var sortMode: SiteManagerSortMode {
        SiteManagerSortMode(rawValue: sortModeRaw) ?? .manual
    }

    private func selectQualitySort() {
        if isSortingList {
            withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
                isSortingList = false
            }
        }
        sortModeRaw = SiteManagerSortMode.quality.rawValue
    }

    private func selectManualSort() {
        sortModeRaw = SiteManagerSortMode.manual.rawValue
        guard canDragManualOrder else {
            showToast("已切回手动顺序，清空筛选后可拖拽调整")
            return
        }
        // 新导入高亮会把源钉在分区首位，与手动顺序冲突，进排序先清掉。
        newImportAliases.removeAll()
        withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
            isSortingList = true
        }
    }

    private func presentAfterSheetDismissal(_ action: @escaping () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.32, execute: action)
    }

    private var currentMirrorAliases: Set<String> {
        Set(viewModel.mirrorAliasGroups.flatMap { $0 })
    }

    private var dirtyGroupCleanupMessage: String {
        let preview = dirtyGroupCleanupPlan.prefix(3).map { item in
            let after = item.cleanedGroup.isEmpty ? "（未分组）" : item.cleanedGroup
            return "「\(item.originalGroup)」→「\(after)」"
        }.joined(separator: "、")
        let suffix = dirtyGroupCleanupPlan.count > 3 ? " 等" : ""
        return "共影响 \(dirtyGroupCleanupPlan.count) 个书源（示例：\(preview)\(suffix)），仅剥离装饰符号与重复标签，不删除任何书源。"
    }

    private var listSnapshot: SiteManagerProjectionCache.Snapshot {
        projectionCache.snapshot(
            owner: ObjectIdentifier(viewModel), revision: viewModel.sourcesRevision,
            sources: viewModel.sources, state: filterState, format: filterFormat,
            group: filterGroup, smartFilter: smartFilter, sortMode: sortMode,
            intelligenceRevision: viewModel.intelligenceRevision,
            qualityScores: viewModel.sourceQualityScores,
            searchFailingAliases: viewModel.searchFailingAliases,
            mirrorAliases: currentMirrorAliases,
            query: appliedSearchText, pinned: pinnedTopIDs,
            newlyImported: newImportAliases)
    }

    private static func indexEntries(for sections: [SiteManagerSectionModel]) -> [SiteManagerIndexBar.Entry] {
        sections.indices
            .filter { $0 < SiteManagerSectionIndex.letters.count && !sections[$0].sources.isEmpty }
            .map { SiteManagerIndexBar.Entry(section: $0, letter: SiteManagerSectionIndex.letter(for: $0)) }
    }

    private var supportedImportTypes: [UTType] {
        SourceImportFileTypes.contentTypes
    }

    private var importPreviewPresentation: Binding<Bool> {
        Binding(
            get: {
                isImportPreviewPresented && viewModel.importPreview != nil
            },
            set: { isPresented in
                if !isPresented {
                    isImportPreviewPresented = false
                    viewModel.cancelImportPreview()
                }
            }
        )
    }

    /// 外部打开的书源（文件、链接）解析完了：和本页「导入」一样弹出预览，由用户确认。
    private func presentExternalImportPreviewIfPending() {
        guard viewModel.isExternalImportPreviewPending else { return }
        viewModel.isExternalImportPreviewPending = false
        presentImportPreviewAfterModalDismissal()
    }

    private func presentImportPreviewAfterModalDismissal() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            if viewModel.importPreview != nil {
                isImportPreviewPresented = true
            }
        }
    }

    private var filteredSources: [SourceSummary] {
        Array(listSnapshot.filteredSources)
    }

    private var siteListBottomPadding: CGFloat {
        if isEditingList { return 240 }
        return isSortingList ? 110 : 48
    }

    /// 当前是否满足拖拽重排门槛：任一筛选/搜索生效、批量编辑、检测或导入中都不许拖。
    private var canDragManualOrder: Bool {
        SourceManualOrderPolicy.canEnterSortMode(
            isFiltered: filterState != .all || filterFormat != .all || filterGroup != .all || smartFilter != .all
                || !appliedSearchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
            isBatchEditing: isEditingList || isSortingList,
            isCheckingSources: viewModel.isCheckingSources,
            isImporting: viewModel.isImporting,
            sourceCount: viewModel.sources.count
        )
    }

    private var disableRedundantMirrorsMessage: String {
        let targets = viewModel.redundantMirrorSources
        let preview = targets.prefix(3).map(\.name).joined(separator: "、")
        let suffix = targets.count > 3 ? "等" : ""
        return "有 \(viewModel.redundantMirrorGroupCount) 组书源在搜索里返回的结果逐条完全相同，多半是同一个站换了域名。"
            + "每组保留一个，禁用\(preview)\(suffix) \(targets.count) 个，搜索能少等这些页面加载。禁用后可随时在「禁用」里重新启用。"
    }

    private var disableSearchFailingMessage: String {
        let targets = viewModel.enabledSearchFailingSources
        let preview = targets.prefix(3).map(\.name).joined(separator: "、")
        let suffix = targets.count > 3 ? "等" : ""
        return "\(preview)\(suffix)在最近 \(SourceSearchHealthStore.flagThreshold) 次以上的搜索里都没有返回结果，"
            + "每次搜索仍要等它们超时。禁用后可随时在「禁用」里重新启用。"
    }

    @ViewBuilder
    private func siteMoreMenuContent(
        filteredSources: SiteManagerSourceCollection,
        visibleSelected: [SourceSummary]
    ) -> some View {
        let exportTargets = isEditingList ? visibleSelected : Array(filteredSources)

        Group {
            Button {
                exportActionTargets()
            } label: {
                Label(
                    isEditingList ? "导出已选（\(exportTargets.count)）" : "导出站点",
                    systemImage: "square.and.arrow.up"
                )
            }
            .disabled(exportTargets.isEmpty)

            Button {
                guard !isEditingList || !selectedRealSources.isEmpty else {
                    showToast("请先选中书源")
                    return
                }
                isCheckSheetPresented = true
            } label: {
                Label(
                    isEditingList ? "检测已选（\(visibleSelected.count)）" : "检测站点",
                    systemImage: "checkmark.shield"
                )
            }
            .disabled(isEditingList && visibleSelected.isEmpty)

            Button {
                isSourceDebuggerPresented = true
            } label: {
                Label("书源调试", systemImage: "ladybug")
            }

            // 只在确实有这样的源时出现：大多数用户的菜单保持原样。
            if !viewModel.enabledSearchFailingSources.isEmpty {
                Button {
                    isDisableSearchFailingConfirmPresented = true
                } label: {
                    Label(
                        "禁用失效站点（\(viewModel.enabledSearchFailingSources.count)）",
                        systemImage: "exclamationmark.triangle"
                    )
                }
            }

            if !viewModel.redundantMirrorSources.isEmpty {
                Button {
                    isDisableRedundantMirrorsConfirmPresented = true
                } label: {
                    Label(
                        "整理重复站点（\(viewModel.redundantMirrorGroupCount) 组）",
                        systemImage: "square.on.square"
                    )
                }
            }
        }

        Divider()

        Group {
            Button(role: .destructive) {
                requestDeleteDisabledSources()
            } label: {
                Label("删除被禁用站点", systemImage: "trash.slash")
            }

            Button(role: .destructive) {
                deleteConfirmation = SiteDeleteConfirmation(
                    title: "删除全部书源",
                    message: "将删除全部 \(viewModel.sources.count) 个书源并清除对应置顶状态。书架、阅读进度和已下载内容会保留；联网阅读需重新导入书源。此操作无法撤销。",
                    sourceIDs: Set(viewModel.sources.map(\.id))
                )
            } label: {
                Label("删除全部书源", systemImage: "trash")
            }
            .disabled(viewModel.sources.isEmpty)
        }
    }

    @ViewBuilder
    private var sourceHealthBanner: some View {
        let failingCount = viewModel.enabledSearchFailingSources.count
        let mirrorGroupCount = viewModel.redundantMirrorGroupCount
        if failingCount > 0 && smartFilter != .failing {
            inlineNoticeBanner(
                icon: "exclamationmark.triangle.fill",
                message: "\(failingCount) 个书源搜索屡次失败",
                secondaryTitle: "查看",
                secondaryAction: { smartFilter = .failing },
                primaryTitle: "禁用",
                primaryAction: { isDisableSearchFailingConfirmPresented = true },
                onDismiss: {
                    withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
                        dismissedHealthBanner = true
                    }
                }
            )
            .transition(.opacity)
        } else if mirrorGroupCount > 0 && smartFilter != .mirrorGroup {
            inlineNoticeBanner(
                icon: "square.on.square",
                message: "发现 \(mirrorGroupCount) 组同站镜像书源",
                secondaryTitle: "查看",
                secondaryAction: { smartFilter = .mirrorGroup },
                primaryTitle: "整理",
                primaryAction: { isDisableRedundantMirrorsConfirmPresented = true },
                onDismiss: {
                    withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
                        dismissedHealthBanner = true
                    }
                }
            )
            .transition(.opacity)
        }
    }

    private func inlineNoticeBanner(
        icon: String,
        message: String,
        secondaryTitle: String? = nil,
        secondaryAction: (() -> Void)? = nil,
        primaryTitle: String,
        primaryAction: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: icon)
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(InkPaper.accent)
            Text(message)
                .appFont(size: 12.5, weight: .medium)
                .foregroundStyle(InkPaper.ink)
                .lineLimit(1)
            Spacer(minLength: 4)
            if let secondaryTitle, let secondaryAction {
                Button(secondaryTitle, action: secondaryAction)
                    .appFont(size: 12.5, weight: .medium)
                    .foregroundStyle(InkPaper.secondaryText)
                    .padding(.horizontal, 6)
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
                    .buttonStyle(.plain)
            }
            Button(primaryTitle, action: primaryAction)
                .appFont(size: 12.5, weight: .semibold)
                .foregroundStyle(InkPaper.accent)
                .padding(.horizontal, 6)
                .frame(minHeight: 36)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(InkPaper.inkTertiary)
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("关闭提示")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .padding(.vertical, 4)
        .background(InkPaper.accentSoft)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .padding(.horizontal, AppSpacing.standard)
        .padding(.top, AppSpacing.xSmall)
    }

    private func requestDirtyGroupCleanup() {
        let plan = viewModel.dirtyGroupCleanupPlan()
        guard !plan.isEmpty else {
            showToast("当前书源分组已很整洁，无需清理")
            return
        }
        dirtyGroupCleanupPlan = plan
        isDirtyGroupCleanupConfirmPresented = true
    }

    private var emptySourceState: some View {
        let isLibraryEmpty = viewModel.sources.isEmpty
        let hasActiveFilters = filterState != .all || filterFormat != .all || filterGroup != .all
            || smartFilter != .all || !searchText.isEmpty
        return AppPageStateView(
            kind: .empty,
            title: isLibraryEmpty ? "还没有站点" : "没有匹配的站点",
            message: isLibraryEmpty
                ? "请从本地文件或 URL 导入站点，导入后会显示在这里。"
                : "当前筛选条件下没有符合的书源。",
            systemImage: "books.vertical",
            actionTitle: isLibraryEmpty ? "导入站点" : (hasActiveFilters ? "清空筛选" : nil),
            action: isLibraryEmpty
                ? { isImportMenuPresented = true }
                : (hasActiveFilters ? {
                    filterState = .all
                    filterFormat = .all
                    filterGroup = .all
                    smartFilter = .all
                    searchText = ""
                    appliedSearchText = ""
                } : nil)
        )
        .frame(maxWidth: .infinity, minHeight: 300)
    }

    private func toggleToTop(for source: SourceSummary) {
        if pinnedTopIDs.contains(source.id) {
            pinnedTopIDs.remove(source.id)
            showToast("已取消置顶")
        } else {
            pinnedTopIDs.insert(source.id)
            showToast("已置顶站点")
        }
        UserDefaults.standard.set(Array(pinnedTopIDs), forKey: "site_manager_pinned_top_ids")
    }

    private func exitEditingMode() {
        withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
            isEditingList = false
            selectedSourceIDs.removeAll()
        }
    }

    private func visibleSelectedSources(in filtered: SiteManagerSourceCollection) -> [SourceSummary] {
        filtered.filter { selectedSourceIDs.contains($0.id) }
    }

    private var currentAvailabilityTargets: [SourceSummary] {
        isEditingList ? selectedRealSources : filteredSources
    }

    private func setEnabledForCurrentTargets(_ enabled: Bool) {
        let targets = currentAvailabilityTargets.filter { $0.isEnabled != enabled }
        guard !targets.isEmpty else {
            showToast(isEditingList ? "请先选中可操作的书源" : "当前筛选下没有可操作的书源")
            return
        }
        Task {
            await viewModel.setSourcesEnabled(targets, enabled: enabled)
            showToast(enabled ? "已启用 \(targets.count) 个书源" : "已禁用 \(targets.count) 个书源")
        }
    }

    private func invertEnabledForTargets() {
        let targets = currentAvailabilityTargets
        guard !targets.isEmpty else {
            showToast(isEditingList ? "请先选中书源" : "当前没有可操作的书源")
            return
        }
        let toEnable = targets.filter { !$0.isEnabled }
        let toDisable = targets.filter(\.isEnabled)
        Task {
            if !toEnable.isEmpty {
                await viewModel.setSourcesEnabled(toEnable, enabled: true)
            }
            if !toDisable.isEmpty {
                await viewModel.setSourcesEnabled(toDisable, enabled: false)
            }
            showToast("已反转 \(targets.count) 个书源的可用性")
        }
    }

    private func toggleSelection(for source: SourceSummary) {
        toggleSelection(for: source.id)
    }

    private func toggleSelection(for id: String) {
        withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
            if selectedSourceIDs.contains(id) {
                selectedSourceIDs.remove(id)
            } else {
                selectedSourceIDs.insert(id)
            }
        }
    }

    private var selectedRealSources: [SourceSummary] {
        visibleSelectedSources(in: listSnapshot.filteredSources)
    }

    private var currentExportTargets: [SourceSummary] {
        isEditingList ? selectedRealSources : filteredSources
    }

    private var currentCheckTargets: [SourceSummary] {
        // Explicit selection (editing) and the disabled tab always run as
        // shown, so banned sources can be re-verified on purpose. Everywhere
        // else already-disabled sources are skipped: re-checking them each
        // batch wastes the budget the auto-disable just saved.
        if isEditingList {
            return selectedRealSources
        }
        if filterState == .disabled {
            return filteredSources
        }
        return filteredSources.filter(\.isEnabled)
    }

    private func selectAllFilteredSources() {
        let visibleIDs = filteredSources.map(\.id)
        guard !visibleIDs.isEmpty else {
            showToast("当前筛选下没有可选择书源")
            return
        }
        withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
            selectedSourceIDs.formUnion(visibleIDs)
        }
    }

    private func clearSelectedSources() {
        let visibleIDs = Set(filteredSources.map(\.id))
        guard !visibleIDs.isEmpty else { return }
        withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
            selectedSourceIDs.subtract(visibleIDs)
        }
    }

    private func invertFilteredSourceSelection() {
        let visibleIDs = Set(filteredSources.map(\.id))
        guard !visibleIDs.isEmpty else {
            showToast("当前筛选下没有可反选书源")
            return
        }

        withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
            let selectedVisibleIDs = selectedSourceIDs.intersection(visibleIDs)
            selectedSourceIDs.subtract(visibleIDs)
            selectedSourceIDs.formUnion(visibleIDs.subtracting(selectedVisibleIDs))
        }
    }

    private func exportActionTargets() {
        exportSources(currentExportTargets)
    }

    private func exportSources(_ sources: [SourceSummary]) {
        guard !sources.isEmpty else {
            showToast(isEditingList ? "请先长按并选中书源" : "没有可导出的书源")
            return
        }

        if sources.contains(where: { $0.format == .xiangse }) {
            xiangseExportCandidates = sources
        } else {
            startExport(sources, xiangseFormat: .xbs)
        }
    }

    private var xiangseExportTitle: String { "导出香色书源" }

    private var xiangseExportMessage: String {
        let sources = xiangseExportCandidates ?? []
        let xiangse = sources.filter { $0.format == .xiangse }.count
        let legado = sources.count - xiangse
        return legado > 0
            ? "选中了香色书源 \(xiangse) 个、阅读书源 \(legado) 个，会分别导出两个文件（阅读书源为 JSON）。"
            : "选中了香色书源 \(xiangse) 个。"
    }

    /// 每种书源一个文件，逐个弹出保存。
    private func startExport(_ sources: [SourceSummary], xiangseFormat: SourceExportBuilder.XiangseFormat) {
        Task {
            do {
                let loaded = try await viewModel.loadSourcesForAction(sources)
                // 只写真正手动排序过的值：未排序的 0 不写显式 customOrder，
                // 避免再导入时被当成作者排在最前而固化顺序。
                let customOrders = Dictionary(
                    sources.filter { $0.customOrder != 0 }.map { ($0.alias, $0.customOrder) },
                    uniquingKeysWith: { first, _ in first }
                )
                exportQueue = try SourceExportBuilder.files(
                    for: loaded, xiangseFormat: xiangseFormat, customOrders: customOrders
                )
                presentNextExport()
            } catch {
                exportQueue.removeAll()
                showToast("导出失败：\(error.localizedDescription)")
            }
        }
    }

    private func presentNextExport() {
        guard !exportQueue.isEmpty else { return }
        exportDocument = SourceExportDocument(file: exportQueue.removeFirst())
        isSourceExporterPresented = true
    }

    private func checkActionTargets() {
        let targets = currentCheckTargets
        guard !targets.isEmpty else {
            showToast(isEditingList ? "请先选中书源" : "当前筛选下没有可检测书源")
            return
        }

        showToast("开始检测 \(targets.count) 个书源")
        Task {
            await viewModel.checkSources(targets, autoDisableInvalid: false)
        }
    }

    /// 设置分组弹层入口：编辑态批量（已选书源）与长按菜单单源共用。
    private func openGroupEditor(for targets: [SourceSummary]) {
        guard !targets.isEmpty else {
            showToast("请先选中要设置分组的书源")
            return
        }
        groupEditTargets = targets
        groupEditorSessionID = UUID()
        isGroupEditPresented = true
    }

    private func openGroupEditorForSelection() {
        openGroupEditor(for: selectedRealSources)
    }

    private func openGroupEditor(for source: SourceSummary) {
        openGroupEditor(for: [source])
    }

    /// 长按菜单「选择」：进入编辑态并选中该书源。
    private func enterEdit(_ source: SourceSummary) {
        withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
            isEditingList = true
            selectedSourceIDs.insert(source.id)
        }
    }

    private func requestDeleteSelectedSources() {
        guard isEditingList else {
            showToast("请先长按并选中书源")
            return
        }
        let targets = selectedRealSources
        guard !targets.isEmpty else {
            showToast("请先选中书源")
            return
        }
        requestDelete(sources: targets, title: "删除被选中书源")
    }

    private func requestDeleteDisabledSources() {
        let targets = filteredSources.filter { !$0.isEnabled }
        guard !targets.isEmpty else {
            showToast("当前筛选下没有禁用书源")
            return
        }
        requestDelete(sources: targets, title: "删除被禁用书源")
    }

    private func requestDelete(sources: [SourceSummary], title: String) {
        guard !sources.isEmpty else { return }
        let preview = sources.prefix(3).map(\.name).joined(separator: "、")
        let suffix = sources.count > 3 ? "等" : ""
        deleteConfirmation = SiteDeleteConfirmation(
            title: title,
            message: "将删除 \(sources.count) 个书源：\(preview)\(suffix)。此操作不可撤销。",
            sourceIDs: Set(sources.map(\.id))
        )
    }

    private func performDelete(ids: Set<String>) {
        let targets = viewModel.sources.filter { ids.contains($0.id) }
        guard !targets.isEmpty else {
            showToast("书源已不存在")
            return
        }

        Task {
            await viewModel.deleteSources(targets)
            let removedIDs = ids.subtracting(Set(viewModel.sources.map(\.id)))
            pinnedTopIDs.subtract(removedIDs)
            UserDefaults.standard.set(Array(pinnedTopIDs), forKey: "site_manager_pinned_top_ids")
            selectedSourceIDs.subtract(removedIDs)
            if selectedSourceIDs.isEmpty {
                withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
                    isEditingList = false
                }
            }
            showToast(viewModel.notice?.message ?? "删除完成")
        }
    }

    private func showToast(_ message: String) {
        if let currentNotice = viewModel.notice, currentNotice.message == message {
            suppressedNoticeID = currentNotice.id
        }
        toastTask?.cancel()
        withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
            toastMessage = message
        }

        toastTask = Task {
            try? await Task.sleep(nanoseconds: 1_900_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(AppMotion.overlay(reduceMotion: reduceMotion)) {
                    toastMessage = nil
                }
            }
        }
    }

    /// 上次忽略剪贴板横幅时的剪贴板版本号：同一份内容不再重复提示，剪贴板变了（复制了新链接）才再弹。
    private static let clipboardDismissedChangeCountKey = "site_manager_clipboard_dismissed_change_count"

    /// 仅探测剪贴板中是否包含 URL，不读取剪贴板正文，在 iOS 16+ 上不会触发系统粘贴权限弹窗。
    private func probeClipboardForURL() {
        #if canImport(UIKit)
        UIPasteboard.general.detectPatterns(for: [.probableWebURL]) { result in
            DispatchQueue.main.async {
                if case .success(let patterns) = result, patterns.contains(.probableWebURL) {
                    let dismissedCount = UserDefaults.standard.object(forKey: Self.clipboardDismissedChangeCountKey) as? Int
                    hasClipboardURLHint = dismissedCount != UIPasteboard.general.changeCount
                } else {
                    hasClipboardURLHint = false
                }
            }
        }
        #endif
    }

    /// 忽略当前这份剪贴板内容的提示：记下 changeCount，重新进入页面同一内容不再弹横幅。
    private func dismissClipboardHint() {
        #if canImport(UIKit)
        UserDefaults.standard.set(UIPasteboard.general.changeCount, forKey: Self.clipboardDismissedChangeCountKey)
        #endif
        dismissedClipboardBanner = true
    }

    private func importFromClipboard() {
        #if canImport(UIKit)
        let validation = SourceImportLinkParser.validatedClipboardText(UIPasteboard.general.string)
        guard let raw = validation.text else {
            showToast(validation.errorMessage ?? "剪贴板为空")
            return
        }
        dismissClipboardHint()
        Task {
            showToast("正在解析剪贴板书源…")
            guard let parsed = await viewModel.importFromURL(raw) else { return }
            if parsed {
                presentImportPreviewAfterModalDismissal()
                showToast("已解析，请确认导入")
            } else {
                showToast(viewModel.notice?.message ?? "剪贴板书源导入失败")
            }
        }
        #else
        showToast("当前平台不支持剪贴板导入")
        #endif
    }
}

private struct SiteDeleteConfirmation: Identifiable {
    let id = UUID()
    let title: String
    let message: String
    let sourceIDs: Set<String>
}

private struct SourceExportDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.json, SourceExportBuilder.xbsType] }

    let data: Data
    let suggestedFilename: String
    let contentType: UTType

    init(file: SourceExportFile) {
        data = file.data
        suggestedFilename = file.filename
        contentType = file.contentType
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        suggestedFilename = configuration.file.filename ?? "book-sources.json"
        contentType = .json
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
