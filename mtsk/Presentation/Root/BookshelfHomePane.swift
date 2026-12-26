//
//  BookshelfHomePane.swift
//  mtsk
//
//  Extracted from RootView for better maintainability
//

import SwiftUI

struct HomeImportActions {
    let onImportDocument: () -> Void
    let onWiFiTransfer: () -> Void
    let onLANReading: () -> Void
    var showsLANProBadge: Bool = false

    /// 把每个动作交给调用方延后执行（例如等底部导航栏的导入浮层收起后再展示系统文件选择器）。
    func deferred(_ schedule: @escaping (@escaping () -> Void) -> Void) -> HomeImportActions {
        HomeImportActions(
            onImportDocument: { schedule(onImportDocument) },
            onWiFiTransfer: { schedule(onWiFiTransfer) },
            onLANReading: { schedule(onLANReading) },
            showsLANProBadge: showsLANProBadge
        )
    }

    /// 只需要展示菜单条目、不接动作的场景（如设置页预览）。
    static let preview = HomeImportActions(onImportDocument: {}, onWiFiTransfer: {}, onLANReading: {})
}

struct HomeImportMenuItems: View {
    let actions: HomeImportActions

    var body: some View {
        Button(action: actions.onImportDocument) {
            Label("导入书籍或书源", systemImage: "square.and.arrow.down")
        }
        Button(action: actions.onLANReading) {
            Label(
                actions.showsLANProBadge ? String(localized: "局域网阅读 · Pro") : String(localized: "局域网阅读"),
                systemImage: "desktopcomputer"
            )
        }
        .accessibilityIdentifier("lanReading.open")
    }
}

enum BookshelfDisplayMode: String {
    case list
    case cover

    var title: String {
        switch self {
        case .list:
            return String(localized: "列表")
        case .cover:
            return String(localized: "书封")
        }
    }
}

struct BookshelfCoverGridLayout: Equatable {
    let horizontalInset: CGFloat
    let columnSpacing: CGFloat
    let rowSpacing: CGFloat
    let columnCount: Int
    let itemWidth: CGFloat
    let itemHeight: CGFloat
    let cornerRadius: CGFloat

    var preset: AppBookCoverPreset {
        .custom(width: itemWidth, height: itemHeight, cornerRadius: cornerRadius)
    }

    static func resolve(
        viewportWidth: CGFloat,
        appearance: ShelfCoverAppearanceKind,
        isAccessibilitySize: Bool,
        booksPerRow: Int = 0
    ) -> BookshelfCoverGridLayout {
        // booksPerRow：书封自定义的「每行书籍量」（1…5）；0 表示沿用各主题原来自动列数规则。
        let chosenCount: Int? = booksPerRow > 0
            ? min(max(booksPerRow, BookshelfRowCustomizationConfiguration.booksPerRowRange.lowerBound),
                  BookshelfRowCustomizationConfiguration.booksPerRowRange.upperBound)
            : nil
        let fullColor = appearance.usesFullColorCoverGrid
        let inset = fullColor ? appearance.fullColorGridPadding : AppSpacing.standard
        let available = max(viewportWidth - inset * 2, 1)
        let preferredGap: CGFloat = fullColor ? 14 : AppSpacing.standard
        let automatic = isAccessibilitySize
            ? max(2, Int((available + preferredGap) / 184))
            : max(3, Int((available + preferredGap) / 124))
        // 保留每行数量偏好。小屏上先缩小间距，单格连最小触控尺寸都放不下时才临时减列。
        let minimum = AppControlMetrics.minimumTouchTarget
        let count = min(chosenCount ?? automatic, max(1, Int(available / minimum)))
        let gapBudget = max(0, available - CGFloat(count) * minimum)
        let spacing = count > 1 ? min(preferredGap, gapBudget / CGFloat(count - 1)) : 0
        let width = max(1, floor((available - CGFloat(count - 1) * spacing) / CGFloat(count)))
        let preset = AppBookCoverPreset.shelfGrid
        let aspectRatio = fullColor ? 1 / 0.71 : preset.height / preset.width
        return BookshelfCoverGridLayout(
            horizontalInset: inset,
            columnSpacing: spacing,
            rowSpacing: fullColor ? appearance.fullColorGridRowSpacing : AppSpacing.standard,
            columnCount: count,
            itemWidth: width,
            itemHeight: max(1, (width * aspectRatio).rounded()),
            cornerRadius: fullColor ? 7 : preset.cornerRadius
        )
    }
}

struct BookshelfCoverGrid<Content: View>: View {
    let viewportWidth: CGFloat
    var booksPerRow: Int = 0
    @ViewBuilder let content: (AppBookCoverPreset) -> Content
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let appearance = ShelfCoverAppearanceKind.active
        // Use the window width so rotation updates both online and local sections together.
        // Every column uses `.top` alignment and an exact uniform cover preset so rows with mixed
        // 1-line / 2-line titles never shift vertically and all covers share identical dimensions.
        let layout = BookshelfCoverGridLayout.resolve(
            viewportWidth: viewportWidth,
            appearance: appearance,
            isAccessibilitySize: dynamicTypeSize.isAccessibilitySize,
            booksPerRow: booksPerRow
        )
        let columns = Array(
            repeating: GridItem(.fixed(layout.itemWidth), spacing: layout.columnSpacing, alignment: .top),
            count: layout.columnCount
        )
        LazyVGrid(columns: columns, alignment: .center, spacing: layout.rowSpacing) {
            content(layout.preset)
        }
        .padding(.horizontal, layout.horizontalInset)
        .padding(.top, 10)
    }
}

private struct DeferredShelfAction: Equatable {
    enum Kind { case open, detail }
    let bookID: String
    let kind: Kind
}

private enum BookshelfSecondaryRoute: Hashable, Identifiable {
    case detail(BookshelfItemViewData)

    var id: String {
        switch self {
        case .detail(let item):
            return "detail-\(item.bookID)"
        }
    }

    var item: BookshelfItemViewData {
        switch self {
        case .detail(let item):
            return item
        }
    }
}

struct BookshelfHomePane<Detail: View, Reader: View>: View {
    @EnvironmentObject private var container: DependencyContainer
    @ObservedObject var viewModel: BookshelfViewModel
    @ObservedObject var localLibrary: LocalBookLibrary
    @ObservedObject private var readingModeOverrides = BookReadingModeOverrideStore.shared
    @Namespace private var detailZoomNamespace
    let viewportWidth: CGFloat
    let bottomSafeAreaInset: CGFloat
    /// 沉浸式顶部内边距：内容顶到屏幕最上沿后，初始内容靠它让开状态栏 + 透明顶栏；
    /// 滚动时内容从状态栏与透明顶栏下方直接穿过。0 = 旧布局（不沉浸）。
    let topContentInset: CGFloat
    let displayMode: BookshelfDisplayMode
    let selectedShelf: BookshelfShelfSelection
    let customGroups: [BookshelfCustomGroup]
    @Binding var isEditing: Bool
    var navigationResetRevision: Int = 0
    var onOpenDiscover: (() -> Void)? = nil
    var onShowPrimaryShelf: (() -> Void)? = nil
    /// 下拉更新的结果提示（装配层转给全局 toast）。
    var onToast: ((String) -> Void)? = nil
    var onToggleDisplayMode: (() -> Void)? = nil
    var onCreateGroupAndMoveOnline: ((String) -> Void)? = nil
    var onCreateGroupAndMoveLocal: ((String) -> Void)? = nil
    var authorSearchFactory: ((String) -> AnyView)? = nil
    /// 第三个参数非空时：详情页是从书架阅读器里的「换源」推进来的，换源成功把结果交回这里，
    /// 由书架原地换掉阅读器，而不是在详情页上再推一个新的。
    let detailFactory: (BookshelfItemViewData, Bool, ((PreparedSourceSwitch) -> Void)?) -> Detail
    /// 阅读目标分流（文字/音频/漫画）由装配层单一真源提供：
    /// 书架首页不得自行判断 sourceType，否则漫画书会被文字阅读器接管。
    /// 第二个参数是换源入口：装配层接到后打开对应书籍的换源页。
    @ViewBuilder let readerFactory: (BookshelfItemViewData, @escaping () -> Void) -> Reader
    /// 装配层接管的开书方式（目前是有声书：交给根视图的全屏播放器）。返回 true 时
    /// 书架不再推阅读页、也不播翻书动画；同样不在书架这里判断 sourceType。
    var opensOutsideNavigation: ((BookshelfItemViewData) -> Bool)? = nil
    let onDelete: (BookshelfItemViewData) -> Void
    /// 沉浸式标题栏：放在滚动内容最上方，随内容一起滚走（悬浮导航栏开启时由根视图传入）。
    var scrollHeader: AnyView? = nil
    @State private var pendingRoute: BookshelfSecondaryRoute?
    /// 阅读器里点「换源」：带换源页的详情页挂在阅读器的导航目标里面，叠在阅读器上（书架 → 阅读器 → 详情 → 换源）。
    /// 以前是设 pendingRoute，它和 readingItem 是并列在书架上的两个 isPresented 目标，同时为真时
    /// SwiftUI 会把阅读器退掉：取消或换源后都落到详情页、阅读器没了。
    @State private var readerSourceSwitchItem: BookshelfItemViewData?
    @State private var readingItem: BookshelfItemViewData?
    /// 首屏临时行期间对某本书发起的操作：补全后用完整的行再执行。临时行没有书源类型
    /// （漫画会落进文字阅读器），也没有自定义书名（编辑器会拿原书名覆盖用户改过的名字）。
    @State private var deferredAction: DeferredShelfAction?
    /// 正在播放翻书/合书动画的书：期间藏起它角上的更新点，免得被截进封面再放大。
    @State private var transitioningBookID: String?
    @AppStorage("bs_sortType") private var bookshelfSortTypeRaw = BookshelfSortMode.mixed.rawValue
    @AppStorage("bs_tapCoverOpensDetail") private var tapCoverOpensDetail = false
    @AppStorage("bs_showUpdateBadge") private var showsUpdateBadge = true
    @AppStorage(BookshelfResumeCardPreference.resumeCardStorageKey) private var resumeCardModeRaw = BookshelfResumeCardPreference.followTheme.rawValue
    @AppStorage(LastActualReadingStore.storageKey) private var lastActualReadingStorageToken: Data = Data()
    @State private var pinnedBookIDs: [String] = BookshelfPinStore.load()
    @StateObject private var swipeSession = BookshelfSwipeSession()
    @StateObject private var localReaderController = LocalBookReaderController(opensFromDetail: false)
    @ObservedObject private var rowCustomization = BookshelfRowCustomizationStore.shared
    @ObservedObject private var coverCustomization = BookshelfRowCustomizationStore.forCover
    @Environment(\.dynamicTypeSize) private var rowTypeSize
    @State private var selectedOnlineBookIDs: Set<String> = []
    @State private var selectedLocalBookIDs: Set<String> = []
    @State private var isApplyingBookSelection = false
    @State private var confirmsSelectedDeletion = false
    /// 新版：书架首次出现的逐行浮入只播一次。
    @State private var hasRevealedRows = false
    /// 排序、多选与显示模式三个入口默认收起，在书架顶部继续下拉后显示。
    @State private var showsShelfTopActions = false

    private var validGroupIDs: Set<String> {
        Set(customGroups.map(\.id))
    }

    private var localBooksForCurrentShelf: [LocalBook] {
        localLibrary.books.filter { $0.matchesShelf(selectedShelf, validGroupIDs: validGroupIDs) }
    }

    /// 在线书与本地书按当前排序模式合并后的统一书架顺序，再整体应用置顶顺序。
    private var shelfEntries: [BookshelfShelfEntry] {
        let online = viewModel.displayCache.value(
            books: viewModel.books,
            revision: viewModel.booksRevision,
            selection: selectedShelf,
            mode: sortMode,
            validGroupIDs: validGroupIDs
        )
        return BookshelfShelfOrdering.ordered(
            onlineSorted: online,
            local: localBooksForCurrentShelf,
            mode: sortMode,
            pinned: pinnedBookIDs
        )
    }

    private var filteredLocalBooks: [LocalBook] {
        shelfEntries.compactMap { entry in
            if case .local(let book) = entry { return book }
            return nil
        }
    }

    private var filteredBooks: [BookshelfItemViewData] {
        shelfEntries.compactMap { entry in
            if case .online(let item) = entry { return item }
            return nil
        }
    }

    private var showsResumeCard: Bool {
        BookshelfResumeCardPreference.fromRaw(resumeCardModeRaw)
            .resolved(themeDefault: ThemePresentationDefaults.active.showsBookshelfResumeCard)
    }

    private var selectedBookCount: Int { selectedOnlineBookIDs.count + selectedLocalBookIDs.count }

    private func togglePin(bookID: String) {
        withAnimation(.easeInOut(duration: 0.25)) {
            pinnedBookIDs = BookshelfPinStore.toggle(bookID, in: pinnedBookIDs)
        }
        UserDefaults.standard.set(pinnedBookIDs, forKey: BookshelfPinStore.key)
    }

    private func togglePin(_ item: BookshelfItemViewData) {
        togglePin(bookID: item.bookID)
    }

    var body: some View {
        ScrollView {
            // 顶栏作为滚动视图的首个固定子视图，首帧即可操作，无需等待书架行创建。
            if let scrollHeader {
                scrollHeader
                    .padding(.top, topContentInset)
            }
            // 只有编辑多选时才固定分组头；平时取消 pinnedViews，避免系统标签栏
            // 无法把该 ScrollView 识别为主滚动视图（导致下滑不自动收起）。
            LazyVStack(alignment: .leading, spacing: 0, pinnedViews: isEditing ? [.sectionHeaders] : []) {
                if showsResumeCard, selectedShelf == .primary, !isEditing,
                   let book = Self.resolvedResumeBook(
                       online: viewModel.books,
                       local: localLibrary.books,
                       storageToken: lastActualReadingStorageToken
                   ) {
                    resumeButton(book)
                }
                // 首次加载完成前不显示刊头：继续阅读大卡会插在刊头上方，提前出现会被连带从上往下推移。
                if !isAwaitingFirstLoad {
                    shelfHeader
                }
                Section {
                    let unifiedEntries = shelfEntries
                    if !unifiedEntries.isEmpty {
                        LocalBookshelfSection(
                            library: localLibrary,
                            entries: unifiedEntries,
                            focusedOnlineBookID: nil,
                            staggerEnabled: AppSkinBehavior.active.staggeredShelfAppear && !hasRevealedRows,
                            onlineListRow: { item, _ in
                                AnyView(listItem(item))
                            },
                            onlineCoverRow: { item, _, preset in
                                AnyView(coverItem(item, preset: preset))
                            },
                            isEditing: isEditing,
                            displayMode: displayMode,
                            viewportWidth: viewportWidth,
                            onOpenLocalBook: { book in localReaderController.open(book, in: localLibrary) },
                            customGroups: customGroups,
                            onToast: onToast,
                            onCreateGroupAndMove: onCreateGroupAndMoveLocal,
                            authorSearchFactory: authorSearchFactory,
                            selectedBookIDs: selectedLocalBookIDs,
                            canChangeSelection: !isApplyingBookSelection,
                            onSelectBook: { id in Self.toggleSelection(id, in: &selectedLocalBookIDs) },
                            onRemoveBook: removeLocalBook,
                            swipeSession: swipeSession,
                            detailZoomNamespace: detailZoomNamespace,
                            pinnedBookIDs: pinnedBookIDs,
                            onTogglePin: { bookID in togglePin(bookID: bookID) }
                        )
                        .onAppear {
                            scheduleShelfRevealIfNeeded()
                        }
                    } else if isAwaitingFirstLoad {
                        BookshelfLoadingPlaceholder(displayMode: displayMode)
                            .transition(.opacity)
                    } else {
                        bookshelfEmptyState
                    }
                } header: {
                    if isEditing { selectionToolbar }
                }
            }
            .frame(width: viewportWidth, alignment: .leading)
            .padding(.top, scrollHeader == nil ? topContentInset : 0)
            .padding(.bottom, bottomSafeAreaInset)
            .background {
                BookshelfTopActionsScrollProbe(
                    onOffsetChanged: { offsetFromTop in updateShelfTopActions(offsetFromTop: offsetFromTop) },
                    onPullDown: { setShelfTopActionsVisible(true) }
                )
                .allowsHitTesting(false)
                .accessibilityHidden(true)
            }
            .background {
                if #unavailable(iOS 16.4) { BookshelfVerticalBounceProbe().allowsHitTesting(false) }
            }
        }
        .ignoresSafeArea(.container, edges: scrollHeader == nil ? .bottom : Edge.Set([.top, .bottom]))
        .hideTopScrollEdgeWhenImmersive(topContentInset > 0)
        .frame(width: viewportWidth)
        .bookshelfVerticalBounce()
        .accessibilityIdentifier("bookshelf.scroll")
        .overlay(alignment: .topTrailing) {
            if let progress = viewModel.catalogRefreshProgress {
                refreshBanner(progress)
                    .padding(.horizontal, ShelfCustomRowMetrics.horizontalInset)
                    .padding(.top, AppSpacing.small)
                    .allowsHitTesting(false)
            }
        }
        .scrollViewRefreshable {
            // 系统刷新控件负责转圈，书架上的提示只显示检查数量。
            await viewModel.load()
            await localLibrary.load()
            let currentShelfBookIDs = Set(filteredBooks.map(\.bookID))
            let summary = await viewModel.refreshAllCatalogs(bookIDs: currentShelfBookIDs)
            guard !Task.isCancelled, !summary.toastMessage.isEmpty else { return }
            onToast?(summary.toastMessage)
        }
        .compatibleNavigationDestination(item: $readingItem) { item in
            readerDestination(for: item)
                .environment(\.bookCloseAction, BookCloseAction { closeReader(item) })
                .environment(\.bookInteractiveCloseAction, BookInteractiveCloseAction(
                    canBegin: { BookOpenAnimator.shared.canBeginInteractiveClose(bookID: item.bookID) },
                    begin: { BookOpenAnimator.shared.beginInteractiveClose(bookID: item.bookID, onFinish: { transitioningBookID = nil }) },
                    update: { BookOpenAnimator.shared.updateInteractiveClose(progress: $0) },
                    finish: { BookOpenAnimator.shared.finishInteractiveClose() },
                    commit: {
                        BookOpenAnimator.shared.commitInteractiveClose {
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) { readingItem = nil }
                        }
                    },
                    cancel: { BookOpenAnimator.shared.cancelInteractiveClose() }
                ))
        }
        .onChangeCompat(of: viewModel.isShowingProvisionalBooks) { provisional in
            guard !provisional, let action = deferredAction else { return }
            deferredAction = nil
            guard let item = viewModel.books.first(where: { $0.bookID == action.bookID }) else { return }
            switch action.kind {
            case .open: openReader(item)
            case .detail: pendingRoute = .detail(item)
            }
        }
        .animation(.easeOut(duration: 0.2), value: isAwaitingFirstLoad)
        // iOS 15/16 切主题不重建书架视图：从关闭浮入的主题切到灯下 / 纸墨时，补上首次浮入的一次性计时。
        .onChangeCompat(of: AppSkinBehavior.active.staggeredShelfAppear) { _ in
            scheduleShelfRevealIfNeeded()
        }
        .onChangeCompat(of: readingItem?.bookID) { bookID in
            // 阅读页从系统返回手势等其他途径离开：不再保留封面截图，恢复更新点。
            guard bookID == nil, let opened = transitioningBookID,
                  !BookOpenAnimator.shared.isAnimating else { return }
            BookOpenAnimator.shared.forgetCover(bookID: opened)
            transitioningBookID = nil
        }
        .compatibleNavigationDestination(item: $pendingRoute) { route in
            detailFactory(route.item, false, nil)
                .appZoomDestination(id: BookshelfShelfEntry.online(route.item).id, in: detailZoomNamespace)
        }
        .onChangeCompat(of: navigationResetRevision) { _ in
            pendingRoute = nil
            readerSourceSwitchItem = nil
            readingItem = nil
            deferredAction = nil
            requestedLocalBookID = nil
            isEditing = false
            showsShelfTopActions = false
        }
        .onChangeCompat(of: isEditing) { editing in
            resetRevealedRow()
            if !editing {
                clearSelection()
                showsShelfTopActions = false
            }
        }
        .onChangeCompat(of: displayMode) { _ in
            resetRevealedRow()
        }
        .onChangeCompat(of: selectedShelf) { _ in
            clearSelection()
            showsShelfTopActions = false
            resetRevealedRow()
        }
        .fullScreenCover(item: $localReaderController.readingBook) { book in
            LocalBookReaderCover(controller: localReaderController, book: book, library: localLibrary)
        }
        .onChangeCompat(of: viewModel.booksRevision) { _ in
            guard !viewModel.isShowingProvisionalBooks, !selectedOnlineBookIDs.isEmpty else { return }
            selectedOnlineBookIDs.formIntersection(filteredBooks.map(\.bookID))
        }
        .onChangeCompat(of: localLibrary.books) { _ in
            guard !selectedLocalBookIDs.isEmpty else { return }
            selectedLocalBookIDs.formIntersection(filteredLocalBooks.map(\.id))
        }
        .alert("删除选中的书籍？", isPresented: $confirmsSelectedDeletion) {
            Button("取消", role: .cancel) {}
            Button("删除", role: .destructive) { applySelection(.delete) }
        } message: {
            Text("将永久删除选中的书籍及其应用内数据。")
        }
        .onDisappear {
            showsShelfTopActions = false
            resetRevealedRow()
        }
        .ignoresSafeArea(.keyboard)
    }

    private func updateShelfTopActions(offsetFromTop: CGFloat) {
        setShelfTopActionsVisible(BookshelfTopActionsRevealPolicy.updatedVisibility(
            previous: showsShelfTopActions,
            offsetFromTop: offsetFromTop
        ))
    }

    private func setShelfTopActionsVisible(_ visible: Bool) {
        guard visible != showsShelfTopActions else { return }
        if UIAccessibility.isReduceMotionEnabled {
            showsShelfTopActions = visible
        } else {
            withAnimation(.easeInOut(duration: 0.18)) {
                showsShelfTopActions = visible
            }
        }
    }

    private var selectionToolbar: some View {
        HStack(spacing: AppSpacing.standard) {
            Text("已选 \(selectedBookCount) 本")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("bookshelf.selection.count")
            Spacer(minLength: 0)
            BookshelfMoveGroupMenu(
                bookID: "selection",
                currentGroupID: selectionGroupID,
                customGroups: customGroups,
                onSelectGroup: { applySelection(.move($0)) },
                compactLabel: true
            )
            .disabled(selectedBookCount == 0 || (customGroups.isEmpty && selectedShelf == .primary))
            Button(role: .destructive) { confirmsSelectedDeletion = true } label: {
                Image(systemName: "trash")
                    .frame(minWidth: AppControlMetrics.minimumTouchTarget, minHeight: AppControlMetrics.minimumTouchTarget)
            }
            .foregroundStyle(.red)
            .accessibilityLabel("删除所选书籍")
            .accessibilityIdentifier("bookshelf.selection.delete")
            .disabled(selectedBookCount == 0)
            Button("完成") { isEditing = false }
                .accessibilityIdentifier("bookshelf.selection.done")
        }
        .disabled(isApplyingBookSelection)
        .padding(.horizontal, AppSpacing.standard)
        .frame(minHeight: AppControlMetrics.minimumTouchTarget)
        .background(InkPaper.surface)
        .overlay(alignment: .bottom) { Divider() }
    }

    private var selectionGroupID: String? {
        guard case .custom(let groupID) = selectedShelf else { return nil }
        return groupID
    }

    private func clearSelection() {
        selectedOnlineBookIDs.removeAll()
        selectedLocalBookIDs.removeAll()
        confirmsSelectedDeletion = false
    }

    private static func toggleSelection(_ id: String, in selection: inout Set<String>) {
        if !selection.insert(id).inserted { selection.remove(id) }
    }

    private enum SelectionAction {
        case move(String?)
        case delete
    }

    private func applySelection(_ action: SelectionAction) {
        guard !isApplyingBookSelection else { return }
        let onlineIDs = filteredBooks.map(\.bookID).filter { selectedOnlineBookIDs.contains($0) }
        let localBooks = filteredLocalBooks.filter { selectedLocalBookIDs.contains($0.id) }
        let count = onlineIDs.count + localBooks.count
        guard count > 0 else { return }
        isApplyingBookSelection = true
        Task { @MainActor in
            defer { isApplyingBookSelection = false }
            var onlineSucceeded: Set<String> = []
            var localSucceeded: Set<String> = []
            let message: String
            switch action {
            case .move(let groupID):
                onlineSucceeded = await viewModel.move(bookIDs: onlineIDs, toGroupID: groupID)
                let localIDs = Set(localBooks.map(\.id))
                do {
                    if !localIDs.isEmpty { try await localLibrary.move(ids: localIDs, toGroupID: groupID) }
                    localSucceeded = localIDs
                } catch {
                    localLibrary.errorMessage = error.localizedDescription
                }
                message = String(localized: "已移动 \(onlineSucceeded.count + localSucceeded.count) 本书籍")
            case .delete:
                for id in onlineIDs {
                    if await viewModel.remove(bookID: id) { onlineSucceeded.insert(id) }
                }
                for book in localBooks {
                    if await removeLocalBook(book) { localSucceeded.insert(book.id) }
                }
                message = String(localized: "已删除 \(onlineSucceeded.count + localSucceeded.count) 本书籍")
            }
            selectedOnlineBookIDs.subtract(onlineSucceeded)
            selectedLocalBookIDs.subtract(localSucceeded)
            let failures = count - onlineSucceeded.count - localSucceeded.count
            onToast?(failures == 0 ? message : String(localized: "\(message)，\(failures) 本处理失败"))
        }
    }

    private func removeLocalBook(_ book: LocalBook) async -> Bool {
        let id = LocalBookReadAloudSource.bookID(for: book)
        await ReadAloudSessionStore.shared.abandonResume(for: id)
        guard await localLibrary.remove(book) else { return false }
        do {
            try await container.readAloudProgressRepository.retire(bookID: id)
            try await container.readAloudProgressRepository.remove(bookID: id)
            try await container.bookmarkRepository.removeBook(bookID: id)
            try await container.bookAnnotationRepository.removeBook(bookID: id)
        } catch {
            localLibrary.errorMessage = "本地阅读数据清理失败：\(error.localizedDescription)"
        }
        return true
    }

    /// 首次出现 1.2 秒后停用书架浮入，之后滚动进来的行直接显示。
    private func scheduleShelfRevealIfNeeded() {
        guard !shelfEntries.isEmpty,
              AppSkinBehavior.active.staggeredShelfAppear, !hasRevealedRows else { return }
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_200_000_000)
            hasRevealedRows = true
        }
    }

    private func resetRevealedRow() {
        swipeSession.close(animated: false)
    }

    private static func resolvedResumeBook(
        online: [BookshelfItemViewData],
        local: [LocalBook],
        storageToken _: Data
    ) -> ShelfResumeBook? {
        ShelfResumeBook.latest(
            online: online,
            local: local,
            lastReading: LastActualReadingStore.shared.latest
        )
    }

    private func resumeButton(_ book: ShelfResumeBook) -> some View {
        let kind: ReaderDestinationKind
        switch book {
        case .online(let item): kind = ReaderDestinationKind(sourceType: resolvedSourceType(for: item))
        case .local: kind = .text
        }
        let card = ShelfResumeCard(book: book, kind: kind)
        return Button {
            guard !BookshelfSwipeGate.isDrawerDragging, !BookshelfSwipeGate.shouldSuppressTap() else { return }
            switch book {
            case .online(let item): openReader(item)
            case .local(let item): localReaderController.open(item, in: localLibrary)
            }
        } label: {
            if ShelfCoverAppearanceKind.active.headerStyle == .masthead {
                switch book {
                case .online(let item):
                    DengxiaHeroCard(
                        sourceID: item.sourceID, coverURL: item.coverURL, localPath: item.localCoverPath,
                        title: item.title, author: item.author, kicker: Self.dengxiaKicker(item),
                        subtitle: book.subtitle, progress: Self.dengxiaProgress(item), buttonTitle: card.actionTitle
                    )
                    .contentShape(Rectangle())
                case .local(let item):
                    DengxiaHeroCard(
                        sourceID: "local", coverURL: nil, localPath: Self.dengxiaCoverPath(item),
                        title: item.title, author: item.author, kicker: Self.dengxiaKicker(item),
                        subtitle: book.subtitle, progress: Self.dengxiaProgress(item), buttonTitle: card.actionTitle
                    )
                    .contentShape(Rectangle())
                }
            } else {
                card.padding(.horizontal, 16)
            }
        }
        .buttonStyle(AppPressableButtonStyle())
        .accessibilityIdentifier("bookshelf.continue")
        .accessibilityLabel("\(card.actionTitle)，\(book.title)，\(book.subtitle)")
        .padding(.top, 4)
    }

    private var shelfDisplayTitle: String {
        switch selectedShelf {
        case .primary:
            return String(localized: "默认书架")
        case .custom(let id):
            return customGroups.first { $0.id == id }?.name ?? String(localized: "藏书")
        }
    }

    private var shelfHeader: some View {
        let count = filteredBooks.count + filteredLocalBooks.count
        let showsHeaderSort = ThemePresentationDefaults.active.bookshelfSortPlacement == .header
        let showsActions = showsShelfTopActions || isEditing
        // 导入入口统一由根视图顶栏右侧的「+」菜单提供，刊头不再重复放置加号。
        return Group {
            switch ShelfCoverAppearanceKind.active.headerStyle {
            case .masthead:
                BookshelfDengxiaHeaderBar {
                    if case .custom = selectedShelf {
                        VStack(alignment: .leading, spacing: 2) {
                            DengxiaHeading(title: shelfDisplayTitle, count: String(localized: "\(count) 本"))
                            primaryShelfReturnTrigger {
                                BookshelfDengxiaReturnPrimaryLabel()
                            }
                        }
                        .accessibilityElement(children: .contain)
                        .accessibilityIdentifier("bookshelf.activeGroup.banner")
                    } else {
                        DengxiaHeading(title: shelfDisplayTitle, count: String(localized: "\(count) 本"))
                    }
                } sort: {
                    if showsHeaderSort {
                        shelfSortMenu {
                            BookshelfDengxiaHeaderIconLabel(systemImage: "arrow.up.arrow.down", iconSize: 14)
                        }
                        .topShelfActionVisibility(showsActions)
                    }
                } selection: {
                    shelfSelectionTrigger {
                        BookshelfDengxiaHeaderIconLabel(systemImage: "checkmark.circle", iconSize: 15)
                    }
                    .topShelfActionVisibility(showsActions)
                } display: {
                    shelfDisplayTrigger { mode in
                        BookshelfDengxiaHeaderIconLabel(
                            systemImage: mode == .cover ? "list.bullet" : "square.grid.2x2",
                            iconSize: 14
                        )
                    }
                    .topShelfActionVisibility(showsActions)
                }
            case .standard:
                BookshelfStandardHeaderBar {
                    if case .custom(let id) = selectedShelf,
                       let group = customGroups.first(where: { $0.id == id }) {
                        activeCustomShelfBanner(groupName: group.name, count: count)
                    }
                } sort: {
                    if showsHeaderSort {
                        shelfSortMenu {
                            BookshelfStandardHeaderIconLabel(systemImage: "arrow.up.arrow.down", iconSize: 15)
                        }
                        .topShelfActionVisibility(showsActions)
                    }
                } selection: {
                    shelfSelectionTrigger {
                        BookshelfStandardHeaderIconLabel(systemImage: "checkmark.circle", iconSize: 15)
                    }
                    .topShelfActionVisibility(showsActions)
                } display: {
                    shelfDisplayTrigger { mode in
                        BookshelfStandardHeaderIconLabel(
                            systemImage: mode == .cover ? "list.bullet" : "square.grid.2x2",
                            iconSize: 15
                        )
                    }
                    .topShelfActionVisibility(showsActions)
                }
            }
        }
    }

    private func shelfSortMenu<MenuLabel: View>(
        @ViewBuilder label: () -> MenuLabel
    ) -> some View {
        Menu {
            BookshelfSortMode.menuItems(selected: sortMode) { mode in
                bookshelfSortTypeRaw = mode.rawValue
            }
        } label: {
            label()
        }
        .accessibilityLabel("书架排序")
        .accessibilityValue(Text(sortMode.title))
        .accessibilityIdentifier("bookshelf.sort")
    }

    @ViewBuilder
    private func shelfSelectionTrigger<Label: View>(
        @ViewBuilder label: () -> Label
    ) -> some View {
        if !isEditing, !filteredBooks.isEmpty || !filteredLocalBooks.isEmpty {
            Button { isEditing = true } label: {
                label()
            }
            .buttonStyle(AppPressableButtonStyle())
            .accessibilityLabel(String(localized: "多选书籍"))
            .accessibilityIdentifier("bookshelf.selection.start")
        }
    }

    @ViewBuilder
    private func shelfDisplayTrigger<Label: View>(
        @ViewBuilder label: (_ mode: BookshelfDisplayMode) -> Label
    ) -> some View {
        if let onToggleDisplayMode {
            Button(action: onToggleDisplayMode) {
                label(displayMode)
            }
            .buttonStyle(AppPressableButtonStyle())
            .accessibilityLabel(displayMode == .cover ? String(localized: "切换为列表") : String(localized: "切换为书封"))
            .accessibilityIdentifier("bookshelf.display.toggle")
        }
    }

    @ViewBuilder
    private func primaryShelfReturnTrigger<Label: View>(
        @ViewBuilder label: () -> Label
    ) -> some View {
        if let onShowPrimaryShelf {
            Button(action: onShowPrimaryShelf) {
                label()
            }
            .buttonStyle(.plain)
            .accessibilityLabel(String(localized: "默认书架"))
        }
    }

    /// 大卡小标题：「继续阅读 · 2 小时前」。
    static func dengxiaKicker(_ item: BookshelfItemViewData) -> String {
        let record = LastActualReadingStore.shared.latest
        let date = record.flatMap { !$0.isLocal && $0.bookID == item.bookID ? $0.lastReadAt : nil }
        return dengxiaKicker(date: date ?? item.updatedAt)
    }

    /// 本地书的大卡小标题：取最近一次实际阅读时间，缺省退回书上的最后阅读 / 导入时间。
    static func dengxiaKicker(_ item: LocalBook) -> String {
        let record = LastActualReadingStore.shared.latest
        let date = record.flatMap { $0.isLocal && $0.bookID == item.id ? $0.lastReadAt : nil }
            ?? item.lastReadAt ?? item.importedAt
        return dengxiaKicker(date: date)
    }

    private static func dengxiaKicker(date: Date) -> String {
        let formatter = RelativeDateTimeFormatter()
        formatter.locale = .autoupdatingCurrent
        formatter.unitsStyle = .full
        let interval = date.timeIntervalSinceNow
        guard interval < -60 else { return String(localized: "继续阅读 · 刚刚") }
        return String(localized: "继续阅读 · \(formatter.localizedString(fromTimeInterval: interval))")
    }

    /// 阅读进度：当前章序 / 已知章数；不知道章数时不画进度线。
    static func dengxiaProgress(_ item: BookshelfItemViewData) -> Double? {
        if let fraction = item.comicReadFraction { return fraction }
        guard let total = item.cachedChapterCount, total > 0, item.chapterIndex >= 0 else { return nil }
        return min(Double(item.chapterIndex + 1) / Double(total), 1)
    }

    /// 本地书阅读进度：与书架列表共用已存全书进度；PDF（页数未知）或未读时不画进度线。
    static func dengxiaProgress(_ item: LocalBook) -> Double? {
        guard item.format != .pdf, item.lastReadAt != nil, !item.chapters.isEmpty else { return nil }
        return item.storedWholeBookProgress
    }

    /// 本地书封面：把书目录内的相对路径解析成绝对路径，交给与在线书相同的灯下封面组件。
    static func dengxiaCoverPath(_ item: LocalBook) -> String? {
        item.effectiveCoverPath.flatMap {
            try? LocalBookFiles.resource($0, in: LocalBookFiles.directory(item.id)).path
        }
    }

    private func activeCustomShelfBanner(groupName: String, count: Int) -> some View {
        let isInk = AppSkinLayout.active.homeHeader.isInk
        return HStack(spacing: 8) {
            Image(systemName: "folder")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(isInk ? InkPaper.accent : AppPalette.navigationTint)
            Text(groupName)
                .appFont(size: 14, weight: .semibold)
                .foregroundStyle(InkPaper.primaryStyle)
                .lineLimit(1)
            Text("(\(count)本)")
                .appFont(size: 13)
                .foregroundStyle(InkPaper.secondaryStyle)
            Spacer(minLength: 8)
            primaryShelfReturnTrigger {
                Text(String(localized: "默认书架"))
                    .appFont(size: 13, weight: .medium)
                    .foregroundStyle(isInk ? InkPaper.accent : AppPalette.navigationTint)
            }
        }
        .padding(.horizontal, AppSpacing.standard)
        .padding(.vertical, 9)
        .background(isInk ? InkPaper.fill : Color(.secondarySystemGroupedBackground))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("bookshelf.activeGroup.banner")
    }

    private func fullColorCard(_ item: BookshelfItemViewData, preset: AppBookCoverPreset) -> some View {
        let appearance = ShelfCoverAppearanceKind.active
        let card = VStack(alignment: .leading, spacing: 7) {
            Group {
                if appearance.usesDengxiaCover {
                    DengxiaCover(sourceID: item.sourceID, coverURL: item.coverURL, localPath: item.localCoverPath,
                                 title: item.title, author: item.author, width: preset.width, height: preset.height)
                } else {
                    AppBookCoverView(sourceID: item.sourceID, coverURL: item.coverURL,
                                     localPath: item.localCoverPath, title: item.title,
                                     sourceType: resolvedSourceType(for: item),
                                     preset: preset)
                }
            }
                .bookCoverAnchor(item.bookID)
                .overlay(alignment: .bottomTrailing) {
                    if isAudioBook(item) {
                        AppBookCoverView.audioPlayBadge(diameter: 26)
                            .padding(6)
                    }
                }
                .overlay(alignment: .topTrailing) {
                    if shouldShowUpdate(item), item.bookID != transitioningBookID, !isEditing {
                        Text(item.unreadChapterCount.map { $0 > 99 ? "99+" : String(localized: "\($0) 章") } ?? String(localized: "新"))
                            .appFont(size: 10, weight: .medium)
                            .foregroundStyle(ShelfCoverAppearanceKind.active.updateBadgeTextColor)
                            .padding(.horizontal, 6)
                            .frame(height: 18)
                            .background(Capsule().fill(InkPaper.accent))
                            .padding(6)
                            .accessibilityLabel("有更新")
                    }
                }
            ShelfRowFieldsView(presentation: coverTextPresentation(for: item, preset: preset))
        }
        .frame(width: preset.width, alignment: .leading)
        return card
    }

    /// 书封卡片下方文字区：使用书封自定义配置，按当前块宽相对 3 列基准自适应缩放。
    private func coverTextPresentation(for item: BookshelfItemViewData,
                                       preset: AppBookCoverPreset) -> ShelfRowPresentation {
        ShelfCoverTextMetrics.presentation(
            viewportWidth: viewportWidth, appearance: .active, itemWidth: preset.width, size: rowTypeSize,
            configuration: coverCustomization.configuration,
            values: ShelfCustomRowValues(online: item, sourceType: resolvedSourceType(for: item))
        )
    }

    private var sortMode: BookshelfSortMode {
        BookshelfSortMode.fromPersistedValue(bookshelfSortTypeRaw)
    }

    @ViewBuilder
    private func listItem(_ item: BookshelfItemViewData) -> some View {
        let sourceType = resolvedSourceType(for: item)
        let presentation = ShelfCustomRowMetrics.presentation(
            viewportWidth: viewportWidth, editing: isEditing, size: rowTypeSize,
            configuration: rowCustomization.configuration,
            values: ShelfCustomRowValues(online: item, sourceType: sourceType)
        )
        Group {
            if isEditing {
                selectionCell(for: item) {
                    bookshelfRow(item, sourceType: sourceType, presentation: presentation)
                }
            } else {
                BookshelfSwipeRow(
                    session: swipeSession,
                    rowHeight: presentation.rowHeight,
                    isPinned: pinnedBookIDs.contains(item.bookID),
                    onPin: { togglePin(item) },
                    onDetail: { openBookDetail(item) },
                    onDelete: { onDelete(item) },
                    onTap: { openReader(item) },
                    onTapCover: tapCoverOpensDetail ? { openBookDetail(item) } : nil
                ) { coverAction in
                    bookshelfRow(item, sourceType: sourceType, presentation: presentation,
                                 coverAction: coverAction)
                        .contextMenu {
                            bookshelfContextMenu(for: item)
                        }
                        .accessibilityElement(children: coverAction == nil ? .combine : .contain)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityHint("轻点继续阅读，左滑置顶、查看详情或删除，长按置顶、查看详情、移动分组或删除")
                        .accessibilityIdentifier("bookshelf.item.\(item.title)")
                }
            }
        }
    }

    @ViewBuilder
    private func styledCard(_ item: BookshelfItemViewData, preset: AppBookCoverPreset) -> some View {
        if ShelfCoverAppearanceKind.active.usesFullColorCoverGrid {
            fullColorCard(item, preset: preset)
        } else {
            coverCard(item, preset: preset)
        }
    }

    @ViewBuilder
    private func coverItem(_ item: BookshelfItemViewData, preset: AppBookCoverPreset) -> some View {
        Group {
            if isEditing {
                selectionCell(for: item) { styledCard(item, preset: preset) }
            } else {
                Button {
                    guard !BookshelfSwipeGate.isDrawerDragging,
                          !BookshelfSwipeGate.shouldSuppressTap() else { return }
                    handleBookTap(item)
                } label: {
                    styledCard(item, preset: preset)
                }
                .buttonStyle(AppPressableButtonStyle())
                .accessibilityIdentifier("bookshelf.item.\(item.title)")
                .contextMenu {
                    bookshelfContextMenu(for: item)
                }
                .accessibilityHint("轻点继续阅读，长按置顶、查看详情、移动分组或删除")
            }

        }
    }

    private func selectionCell<Label: View>(for item: BookshelfItemViewData, @ViewBuilder label: @escaping () -> Label) -> some View {
        BookshelfSelectionButton(
            title: item.title,
            identifier: "bookshelf.item.\(item.title)",
            isSelected: selectedOnlineBookIDs.contains(item.bookID),
            isCover: displayMode == .cover,
            action: { Self.toggleSelection(item.bookID, in: &selectedOnlineBookIDs) },
            label: label
        )
        .disabled(isApplyingBookSelection)
    }

    /// 封面放大并翻开，铺满屏幕时无动画推入阅读页；不能播放时按原来的方式推入。
    /// 临时行期间先记下操作，补全后再执行；平时直接执行。
    private func whenEnriched(_ item: BookshelfItemViewData, _ kind: DeferredShelfAction.Kind, perform: () -> Void) {
        if viewModel.isShowingProvisionalBooks {
            deferredAction = DeferredShelfAction(bookID: item.bookID, kind: kind)
        } else {
            perform()
        }
    }

    /// 第一次读书架（在线书架与本地书架）完成前，还不能断定书架是空的。
    private var isAwaitingFirstLoad: Bool {
        !viewModel.hasLoadedOnce || !localLibrary.hasLoadedOnce
    }

    private func handleBookTap(_ item: BookshelfItemViewData) {
        if tapCoverOpensDetail {
            openBookDetail(item)
        } else {
            openReader(item)
        }
    }

    private func openBookDetail(_ item: BookshelfItemViewData) {
        whenEnriched(item, .detail) { pendingRoute = .detail(item) }
    }

    private func openReader(_ item: BookshelfItemViewData) {
        guard readingItem == nil, transitioningBookID == nil,
              !BookOpenAnimator.shared.isAnimating else { return }
        if viewModel.isShowingProvisionalBooks {
            deferredAction = DeferredShelfAction(bookID: item.bookID, kind: .open)
            return
        }
        // 书架行只带目录摘要：没预载完整目录的书先从缓存读一份（一次解码），开书时目录完整、离线也能翻章。
        // 目录长的书还要在后台建好目录快照，不让阅读器在主线程上建。
        // 默认会进文字阅读器、但还没自动识别过类型的书（聚合源漫画/听书），先等目录脚本声明类型再选阅读器。
        if viewModel.needsPreparationBeforeOpening(item) || viewModel.needsMediaTypeResolution(for: item) {
            transitioningBookID = item.bookID
            Task { @MainActor in
                let resolved = await viewModel.resolveMediaTypeBeforeOpening(item)
                let ready = viewModel.needsPreparationBeforeOpening(resolved)
                    ? await viewModel.itemReadyForOpening(resolved) : resolved
                transitioningBookID = nil
                presentReader(ready)
            }
            return
        }
        presentReader(item)
    }

    private func presentReader(_ item: BookshelfItemViewData) {
        guard readingItem == nil, !BookOpenAnimator.shared.isAnimating else { return }
        if opensOutsideNavigation?(item) == true { return }
        guard BookOpenAnimator.shared.canAnimate else {
            readingItem = item
            return
        }
        // 先藏更新点，下一轮 runloop 界面重绘后再截封面。
        transitioningBookID = item.bookID
        DispatchQueue.main.async {
            let animated = BookOpenAnimator.shared.open(bookID: item.bookID) {
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) { readingItem = item }
            }
            if !animated {
                transitioningBookID = nil
                readingItem = item
            }
        }
    }

    /// 阅读页的返回键/上滑退出：合上封面再缩回书架。返回 false 时阅读页自己 dismiss。
    private func closeReader(_ item: BookshelfItemViewData) -> Bool {
        guard readingItem?.bookID == item.bookID else { return false }
        return BookOpenAnimator.shared.close(bookID: item.bookID, pop: {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { readingItem = nil }
        }, onFinish: {
            transitioningBookID = nil
        })
    }

    @ViewBuilder
    private func readerDestination(for item: BookshelfItemViewData) -> some View {
        readerFactory(item, { readerSourceSwitchItem = item })
            .compatibleNavigationDestination(item: $readerSourceSwitchItem) { switching in
                detailFactory(switching, true, { prepared in finishReaderSourceSwitch(prepared) })
            }
    }

    /// 换源成功：退掉详情页回到阅读器，并把阅读器换成新源那本（bookID 变了，阅读器按新 context 重建）。
    /// 新书还没出现在书架列表里时保持原阅读器，用户仍可从书架打开新源。
    private func finishReaderSourceSwitch(_ prepared: PreparedSourceSwitch) {
        readerSourceSwitchItem = nil
        Task { @MainActor in
            await viewModel.load()
            if let switched = viewModel.books.first(where: { $0.bookID == prepared.targetBookID }) {
                readingItem = switched
            }
        }
    }

    @ViewBuilder
    private func bookshelfContextMenu(for item: BookshelfItemViewData) -> some View {
        Button { togglePin(item) } label: {
            pinnedBookIDs.contains(item.bookID)
                ? Label("取消置顶", systemImage: "pin.slash")
                : Label("置顶", systemImage: "pin")
        }
        if item.asSearchBookItem() != nil {
            Button {
                whenEnriched(item, .detail) { pendingRoute = .detail(item) }
            } label: {
                Label("书籍详情", systemImage: "info.circle")
            }
        }
        BookshelfMoveGroupMenu(
            bookID: item.bookID,
            currentGroupID: item.groupID,
            customGroups: customGroups,
            onSelectGroup: { groupID in move(item, to: groupID) },
            onCreateAndMove: onCreateGroupAndMoveOnline.map { handler in { handler(item.bookID) } }
        )
        .disabled(viewModel.isShowingProvisionalBooks)
        Button(role: .destructive) {
            onDelete(item)
        } label: {
            Label("删除", systemImage: "trash")
        }
    }

    private func move(_ item: BookshelfItemViewData, to groupID: String?) {
        Task {
            do {
                try await viewModel.move(bookID: item.bookID, toGroupID: groupID)
                onToast?(String(localized: "已移动书籍分组"))
            } catch {
                onToast?(String(localized: "移动失败：\(error.localizedDescription)"))
            }
        }
    }

    @ViewBuilder
    private var bookshelfEmptyState: some View {
        if let errorMessage = viewModel.errorMessage, !errorMessage.isEmpty {
            AppPageStateView(
                kind: .error,
                title: String(localized: "书架加载失败"),
                message: errorMessage,
                systemImage: "exclamationmark.triangle"
            )
            .padding(.top, 24)
        } else {
            AppPageStateView(
                kind: .empty,
                title: emptyStateTitle,
                message: emptyStateMessage,
                systemImage: emptyStateSymbol,
                actionTitle: emptyStateActionTitle,
                action: emptyStateAction
            )
            .padding(.top, 24)
        }
    }

    private var emptyStateActionTitle: String? {
        if selectedShelf != .primary, onShowPrimaryShelf != nil {
            return String(localized: "查看默认书架")
        }
        if onOpenDiscover != nil {
            return String(localized: "去发现")
        }
        return nil
    }

    private var emptyStateAction: (() -> Void)? {
        if selectedShelf != .primary, let onShowPrimaryShelf {
            return onShowPrimaryShelf
        }
        return onOpenDiscover
    }

    private var emptyStateSymbol: String {
        switch selectedShelf {
        case .primary:
            return "books.vertical"
        case .custom:
            return "folder"
        }
    }

    private var emptyStateTitle: String {
        switch selectedShelf {
        case .primary:
            return String(localized: "书架还是空的")
        case .custom:
            return String(localized: "分组里还没有书")
        }
    }

    private var emptyStateMessage: String {
        switch selectedShelf {
        case .primary:
            return String(localized: "去发现页找一本开始读，读过的书会出现在这里。")
        case .custom:
            return String(localized: "在默认书架长按书籍，选择「移动到分组」。")
        }
    }

    private func coverCard(_ item: BookshelfItemViewData, preset: AppBookCoverPreset) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            AppBookCoverView(
                sourceID: item.sourceID,
                coverURL: item.coverURL,
                localPath: item.localCoverPath,
                title: item.title,
                sourceType: resolvedSourceType(for: item),
                preset: preset,
                showsAudioPlayBadge: true
            )
            .bookCoverAnchor(item.bookID)
            .overlay(alignment: .topTrailing) {
                if shouldShowUpdate(item), item.bookID != transitioningBookID {
                    if ShelfCoverAppearanceKind.active.usesInkUpdateDot {
                        inkUpdateDot
                            .offset(x: 3, y: -3)
                    } else {
                        updateDot
                            .offset(x: 3, y: -3)
                    }
                }
            }
            ShelfRowFieldsView(presentation: coverTextPresentation(for: item, preset: preset))
        }
        .frame(width: preset.width, alignment: .leading)
    }

    @ViewBuilder
    private func bookshelfRow(
        _ item: BookshelfItemViewData, sourceType: String?, presentation: ShelfRowPresentation,
        coverAction: (() -> Void)? = nil
    ) -> some View {
        ShelfCustomListRow(presentation: presentation) {
            listCover(for: item, action: coverAction) {
                AppBookCoverView(
                    sourceID: item.sourceID,
                    coverURL: item.coverURL,
                    localPath: item.localCoverPath,
                    title: item.title,
                    sourceType: sourceType,
                    preset: .shelfRow
                )
                .bookCoverAnchor(item.bookID)
                .overlay(alignment: .topTrailing) {
                    if shouldShowUpdate(item), item.bookID != transitioningBookID {
                        Group {
                            if ShelfListAppearanceKind.active.usesInkLayout {
                                inkUpdateDot
                            } else {
                                updateDot
                            }
                        }
                        .offset(x: 3, y: -3)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func listCover<Cover: View>(
        for item: BookshelfItemViewData, action: (() -> Void)?, @ViewBuilder cover: () -> Cover
    ) -> some View {
        if let action {
            Button(action: action, label: cover)
                .buttonStyle(.plain)
                .accessibilityLabel("查看《\(item.title)》详情")
                .accessibilityIdentifier("bookshelf.cover.detail.\(item.title)")
        } else {
            cover()
        }
    }

    /// 新版更新点：朱砂实心点 + 纸色描边 + 一圈柔光。
    private var inkUpdateDot: some View {
        Circle()
            .fill(InkPaper.accent)
            .frame(width: 10, height: 10)
            .overlay(Circle().stroke(InkPaper.canvas, lineWidth: 2))
            .shadow(color: InkPaper.accent.opacity(0.45), radius: 3, x: 0, y: 1)
    }

    private var updateDot: some View {
        Circle()
            .fill(XiangseStyle.readerAccent)
            .frame(width: 10, height: 10)
            .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 1.5))
    }

    /// 有未读章节才显示小红点。以前按"updatedAt 距今不到 48 小时"判断，那其实是最近读过，
    /// 不是有更新。
    private func shouldShowUpdate(_ item: BookshelfItemViewData) -> Bool {
        showsUpdateBadge && !item.isUpdatePaused && (item.unreadChapterCount ?? 0) > 0
    }

    private func resolvedSourceType(for item: BookshelfItemViewData) -> String? {
        // 读 revision 是为了让 SwiftUI 在书源级阅读模式变化时重算。
        _ = readingModeOverrides.revision
        return item.resolvedReadingSourceType()
    }

    private func isAudioBook(_ item: BookshelfItemViewData) -> Bool {
        ReaderDestinationKind(sourceType: resolvedSourceType(for: item)) == .audio
    }

    private func refreshBanner(_ progress: BookshelfRefreshProgress) -> some View {
        Text("正在检查更新 \(progress.completed)/\(progress.total)")
            .appFont(size: 13)
            .foregroundStyle(.secondary)
            .padding(.horizontal, AppSpacing.compact)
            .padding(.vertical, 8)
            .appGlass(in: Capsule())
            .accessibilityElement(children: .combine)
            .accessibilityIdentifier("bookshelf.refresh.progress")
    }
}

private extension View {
    /// 书架顶部的排序 / 多选 / 显示模式入口默认收起但保留占位，继续下拉后再显示。
    @ViewBuilder
    func topShelfActionVisibility(_ visible: Bool) -> some View {
        self
            .opacity(visible ? 1 : 0)
            .allowsHitTesting(visible)
            .accessibilityHidden(!visible)
    }
}
