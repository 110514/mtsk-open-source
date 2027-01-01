//
//  BookDetailView.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct BookDetailView: View {
    private enum ActiveReader: Identifiable {
        case text(ReaderViewModel)
        case comic(ComicLaunchContext)
        case video(VideoReaderRoute)
        case videoPlayer(VideoPlayerViewModel)

        var id: String {
            switch self {
            case .text:
                return "text"
            case .comic:
                return "comic"
            case .video:
                return "video"
            case .videoPlayer:
                return "videoPlayer"
            }
        }
    }

    private struct SourceSwitchPresentation: Hashable, Identifiable {
        var id: String { "source-switch" }
    }

    private struct AuthorSearchPresentation: Hashable, Identifiable {
        let id = UUID()
        let author: String
    }

    private enum MediaCatalogSource: Hashable {
        case inkButton, classicRow
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @EnvironmentObject private var container: DependencyContainer
    @AppStorage("fanjianZi") private var globalFanjianMode = 0
    @ObservedObject private var readingModeOverrides = BookReadingModeOverrideStore.shared
    @StateObject var viewModel: BookDetailViewModel
    @State private var showActionTips = false
    @State private var actionTipMessage = ""
    @State private var actionTipAllowsAuthRetry = false
    @State private var actionTipAllowsCatalogRecovery = false
    @State private var bookshelfNotice: String?
    @AppStorage(BookshelfCustomGroups.storageKey) private var bookshelfGroupsJSON = ""
    @State private var activeReader: ActiveReader?
    @State private var isOpeningReader = false
    @State private var isMediaCatalogPresented = false
    @State private var mediaCatalogPresentation: MediaCatalogSource?
    @State private var mediaCatalogReader: ActiveReader?
    @State private var pendingCatalogChapter: ChapterItem?
    @State private var sourceSwitchPresentation: SourceSwitchPresentation?
    /// 从本页打开的漫画阅读器里点「换源」：换源页挂在阅读器的导航目标里面，叠在阅读器上。
    /// 和 sourceSwitchPresentation 并列挂在本页时，两个 isPresented 目标同时为真，SwiftUI 会把阅读器连同本页一起退掉。
    @State private var readerSourceSwitchPresentation: SourceSwitchPresentation?
    /// 新版：简介展开状态。
    @State private var isIntroExpanded = false
    @State private var editingField: LocalBookEditField?
    @Namespace private var catalogTransitionNamespace
    @StateObject private var editorScroll = LocalBookEditorScroll()
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private func titleAction(size: CGFloat, weight: UIFont.Weight, color: Color,
                             alignment: NSTextAlignment = .natural, serif: Bool = false) -> LocalBookEditAction {
        let scaled = AppScaledFont.scaledSize(size, dynamicTypeSize: dynamicTypeSize, cap: AppScaledFont.contentCap)
        let system = UIFont.systemFont(ofSize: scaled, weight: weight)
        let font: UIFont
        if serif, !appearance.usesDengxiaTitleStyle, let descriptor = system.fontDescriptor.withDesign(.serif) {
            font = UIFont(descriptor: descriptor, size: scaled)
        } else {
            font = system
        }
        return LocalBookEditAction(field: .title, active: $editingField, viewModel: viewModel,
                                   keyboardScroll: editorScroll, titleFont: font, titleColor: color,
                                   titleAlignment: alignment)
    }

    private var introductionAction: LocalBookEditAction {
        LocalBookEditAction(field: .introduction, active: $editingField, viewModel: viewModel, keyboardScroll: editorScroll)
    }
    /// 原生香色书源配了 `shupingList` 时才有值：详情页的「书评」入口。
    @State private var reviewContext: XBSCommunityContext?
    @State private var legadoContentSource: LegadoBookSource?
    @State private var isOpeningSourceReviews = false
    @State private var isReviewSheetPresented = false
    @State private var sourcePickerMode: SourceCoverPickerSheet.Mode?
    @State private var showsLocalInfoEditor = false
    @State private var activeAuthorSearch: AuthorSearchPresentation?
    @State private var activeDownloadBook: DownloadManagementBook?
    @State private var pendingMatchNotice: String?
    @StateObject private var swipeBackGuard = SwipeBackGuard()
    private let autoPresentSourceSwitch: Bool
    /// 书架上的阅读器请求换源时推入本页：换源成功后交回结果，由书架原地换掉下面那个阅读器，
    /// 而不是在本页上再推一个新阅读器（那样返回会回到换源前的旧阅读器）。
    private let onSourceSwitchCompleted: ((PreparedSourceSwitch) -> Void)?
    private let authorSearchFactory: ((String) -> AnyView)?
    private let allowsRootFullScreenBack: Bool
    private let presentsReadersFullScreen: Bool
    private let pushDownloadBook: ((DownloadManagementBook) -> Void)?
    /// 本地书没有在线阅读器模型：点开始阅读或目录章节时交给书架层打开本地阅读器。
    private let onOpenLocalReader: ((LocalBook, ChapterItem?) -> Void)?
    private let onChooseLocalReadingMode: ((LocalBook, LocalBookReadingMode) -> Void)?
    /// 从已打开的阅读器里弹出详情页时：点「继续阅读」或章节直接回到原阅读器，避免叠开第二个阅读器。
    private let onResumeReading: ((ChapterItem?) -> Void)?

    private var detailCoverAnchorID: String { "detail:\(viewModel.bookID)" }

    /// 阅读器是否全屏模态呈现：卡片式详情原有通路，或 iOS 16.x path 驱动根栈
    /// （栈内隐藏链接推阅读器会首帧冻结，见 ReaderPresentationPolicy）。
    private var readerUsesFullScreenCover: Bool {
        ReaderPresentationPolicy.usesFullScreenCover(
            presentsReadersFullScreen: presentsReadersFullScreen,
            pathDrivenStack: RootNavigationMechanism.usesPathDrivenStack
        )
    }
    private var isLocalBook: Bool { viewModel.isLocalBook }

    /// 在线书目录繁简跟随全局 `fanjianZi` 设置；本地书目录保持原文。
    private var catalogConversionMode: Int {
        isLocalBook ? 0 : globalFanjianMode
    }

    private func convertedCatalogText(_ text: String) -> String {
        guard !isLocalBook else { return text }
        return ChineseConverter.convert(text, mode: globalFanjianMode)
    }

    private var coverMenu: DetailCoverMenu {
        DetailCoverMenu(
            canRestoreOriginal: viewModel.localBook?.customCoverPath != nil || viewModel.bookExtra?.customCover != nil,
            notice: $bookshelfNotice,
            onApplyCover: { data in
                try await applyCustomCover(data)
            }
        )
    }

    /// 四套主题共用的详情页封面交互：轻点打开跨源选封、长按支持相册/文件换封与恢复原封面。
    private func interactiveDetailCover<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        Button {
            openCoverPicker()
        } label: {
            content().contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("更换封面")
        .accessibilityIdentifier("detail.changeCover.button")
        .modifier(coverMenu)
    }

    init(
        viewModel: BookDetailViewModel,
        autoPresentSourceSwitch: Bool = false,
        onSourceSwitchCompleted: ((PreparedSourceSwitch) -> Void)? = nil,
        authorSearchFactory: ((String) -> AnyView)? = nil,
        allowsRootFullScreenBack: Bool = false,
        presentsReadersFullScreen: Bool = false,
        pushDownloadBook: ((DownloadManagementBook) -> Void)? = nil,
        onOpenLocalReader: ((LocalBook, ChapterItem?) -> Void)? = nil,
        onChooseLocalReadingMode: ((LocalBook, LocalBookReadingMode) -> Void)? = nil,
        onResumeReading: ((ChapterItem?) -> Void)? = nil
    ) {
        _viewModel = StateObject(wrappedValue: viewModel)
        self.autoPresentSourceSwitch = autoPresentSourceSwitch
        self.onSourceSwitchCompleted = onSourceSwitchCompleted
        self.authorSearchFactory = authorSearchFactory
        self.allowsRootFullScreenBack = allowsRootFullScreenBack
        self.presentsReadersFullScreen = presentsReadersFullScreen
        self.pushDownloadBook = pushDownloadBook
        self.onOpenLocalReader = onOpenLocalReader
        self.onChooseLocalReadingMode = onChooseLocalReadingMode
        self.onResumeReading = onResumeReading
    }

    var body: some View {
        if pushDownloadBook != nil {
            presentedContent
        } else {
            presentedContent.compatibleNavigationDestination(item: $activeDownloadBook) { book in
                DownloadManagementBookView(service: container.downloadManagement, book: book)
            }
        }
    }

    private var presentedContent: some View {
        bodyContent
            .ignoresSafeArea(.keyboard, edges: (isLocalBook || editingField != nil) ? .bottom : [])
            .overlay(alignment: .top) {
                if let bookshelfNotice {
                    AppToastBanner(message: bookshelfNotice)
                        .padding(.top, AppSpacing.compact)
                        .allowsHitTesting(false)
                }
            }
            .task(id: bookshelfNotice) {
                guard bookshelfNotice != nil else { return }
                try? await Task.sleep(nanoseconds: 2_000_000_000)
                if !Task.isCancelled { bookshelfNotice = nil }
            }
            .task(id: viewModel.item.sourceID) {
                guard !autoPresentSourceSwitch, !isLocalBook else { return }
                legadoContentSource = nil
                reviewContext = nil
                guard let stored = try? await container.sourceRepository.fetchSource(alias: viewModel.item.sourceID) else { return }
                let context = await XBSCommunityContext.load(stored: stored, container: container)
                guard !Task.isCancelled else { return }
                legadoContentSource = stored.normalized.legadoSource
                reviewContext = context?.source.supportsBookReviews == true ? context : nil
            }
            .onChange(of: readingModeOverrides.revision) { _ in
                Task { await viewModel.syncReadingModeOverrideFromStore() }
            }
            .sheet(isPresented: $isMediaCatalogPresented, onDismiss: {
                // 等目录收起再推阅读页：iOS 15/16 在 sheet 收起途中 push 会被吞掉。
                guard let chapter = pendingCatalogChapter else { return }
                pendingCatalogChapter = nil
                startReading(at: chapter)
            }) {
                mediaCatalog { chapter in
                    pendingCatalogChapter = chapter
                    isMediaCatalogPresented = false
                }
            }
            .sheet(isPresented: $isReviewSheetPresented) {
                if let reviewContext {
                    XBSBookReviewSheet(
                        context: reviewContext,
                        detailURL: viewModel.detail?.url ?? viewModel.item.detailUrl,
                        book: [
                            "bookName": viewModel.detail?.bookName ?? viewModel.item.bookName,
                            "author": viewModel.detail?.author ?? viewModel.item.author ?? "",
                            "coverUrl": viewModel.detail?.cover ?? viewModel.item.cover ?? "",
                            "intro": viewModel.detail?.desc ?? viewModel.item.desc ?? ""
                        ],
                        title: viewModel.detail?.displayTitle ?? viewModel.item.bookName
                    )
                }
            }
            .sheet(isPresented: $showsLocalInfoEditor, onDismiss: flushPendingMatchNotice) {
                if let book = viewModel.localBook {
                    LocalBookInfoEditorSheet(book: book) { title, author, tags, introduction in
                        try await viewModel.updateLocalBookInfo(
                            title: title,
                            author: author,
                            tags: tags,
                            introduction: introduction
                        )
                        pendingMatchNotice = String(localized: "已更新书籍信息")
                    }
                }
            }
            #if canImport(UIKit)
            .sheet(item: $sourcePickerMode, onDismiss: flushPendingMatchNotice) { mode in
                if let detail = viewModel.detail, mode == .cover || (isLocalBook && viewModel.isInBookshelf) {
                    SourceCoverPickerSheet(
                        initialTitle: detail.displayTitle,
                        author: detail.author,
                        currentSourceID: isLocalBook ? "" : detail.sourceID,
                        currentCoverURL: detail.cover,
                        preferredSourceType: viewModel.currentSourceType,
                        useCase: container.searchBookCoversUseCase,
                        mode: mode,
                        initialReplaceCover: viewModel.localBook?.effectiveCoverPath == nil,
                        onMatchLocal: localMatchAction
                    ) { data in
                        try await applyCustomCover(data)
                    }
                }
            }
            #endif
    }

    private func flushPendingMatchNotice() {
        guard let notice = pendingMatchNotice else { return }
        pendingMatchNotice = nil
        bookshelfNotice = notice
    }

    private var localMatchAction: (@MainActor (Data?, SearchBookItem, Bool) async throws -> Void)? {
        guard isLocalBook else { return nil }
        return { data, item, coverKeptUnchanged in
            try await viewModel.applyMatchedLocalInfo(from: item, coverData: data)
            pendingMatchNotice = coverKeptUnchanged
                ? String(localized: "已匹配书籍信息，封面获取失败，原封面保持不变")
                : String(localized: "匹配成功")
        }
    }

    private var bodyContent: some View {
        Group {
        if autoPresentSourceSwitch {
            sourceSwitchPage
        } else if appearance.usesInkLayout {
            inkContent
        } else {
        VStack(spacing: 0) {
            topBar
            separator

            if viewModel.isLoading, viewModel.detail != nil {
                HStack(spacing: AppSpacing.small) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在刷新数据中...")
                        .appFont(size: 13, weight: .medium)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding(.vertical, 10)
                separator
            }

            ScrollView {
                if let detail = viewModel.displayDetail {
                    VStack(alignment: .leading, spacing: 0) {
                        bookSummarySection(detail: detail)
                        if viewModel.detail != nil {
                            let statistics = BookStatisticsPresentation.items(from: detail.statistics)
                            if !statistics.isEmpty {
                                separator
                                detailSection(title: "数据") {
                                    BookDetailStatisticsGrid(items: statistics)
                                }
                            }
                            separator
                            detailSection(title: "简介") {
                                introSection(detail: detail)
                            }
                            if !isLocalBook {
                                separator
                                detailSection(title: sourceSectionTitle) {
                                    sourceSection(detail: detail)
                                }
                            }
                            if viewModel.isInBookshelf, !isLocalBook {
                                separator
                                detailSection(title: "更新设置") {
                                    bookshelfSettingsSection
                                }
                            }
                            separator
                            detailSection(title: "目录") {
                                catalogSection(detail: detail)
                            }
                        } else {
                            initialDetailLoadingIndicator
                        }
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 10)
                    .padding(.bottom, 18)
                    .appReadableWidth()
                } else if let errorMessage = viewModel.errorMessage {
                    detailErrorStateView(message: errorMessage)
                }
            }
        }
        }
        }
        .background(InkPaper.pageCanvas)
        .bookDetailBottomActionBar {
            if !autoPresentSourceSwitch && !appearance.usesInkLayout && editingField == nil {
                detailActions.appReadableWidth()
            }
        }
        .disableMisTouchDuringSwipeBack(swipeBackGuard)
        .task {
            guard !autoPresentSourceSwitch else { return }
            if viewModel.detail == nil {
                await viewModel.load()
            } else {
                await viewModel.refreshReadingProgress()
            }
        }
        // 普通详情页优先使用系统全屏右滑，独立换源页沿用默认返回范围。
        .hidesNavigationBarCompat(
            !autoPresentSourceSwitch || AppSkinLayout.active.sourceSwitchPage.isInk,
            fullScreenBack: autoPresentSourceSwitch ? nil : FullScreenBackAction(
                guardState: swipeBackGuard, fallback: { dismiss() },
                allowsRootPage: allowsRootFullScreenBack
            )
        )
        .hidesTabBarOnPush()
        .alert("功能提示", isPresented: $showActionTips) {
            if actionTipAllowsAuthRetry {
                Button("登录后重试") {
                    presentAuthLoginForDetail(reason: actionTipMessage)
                }
                Button("取消", role: .cancel) {}
            } else if actionTipAllowsCatalogRecovery {
                Button("重新加载目录") {
                    Task {
                        await viewModel.chapterListViewModel?.load(forceRefresh: true)
                        startReading()
                    }
                }
                Button("换一个书源") { openSourceSwitchPage() }
                Button("取消", role: .cancel) {}
            } else {
                Button("知道了", role: .cancel) {}
            }
        } message: {
            Text(actionTipMessage)
        }
        .onChangeCompat(of: viewModel.errorMessage ?? "") { message in
            guard !message.isEmpty, viewModel.detail != nil else { return }
            showTip(message, allowAuthRetry: viewModel.accessFailure?.kind == .authentication)
        }
        .onChangeCompat(of: activeReader?.id) { id in
            if id == nil {
                BookOpenAnimator.shared.forgetCover(bookID: detailCoverAnchorID)
                Task { await viewModel.refreshReadingProgress() }
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .bookshelfDidChange)) { notification in
            let event = BookshelfChangeEvent.decode(from: notification)
            guard event == .bulkReload || event.affectedBookID == viewModel.bookID else { return }
            Task { await viewModel.refreshReadingProgress() }
        }
        // 有声书播放器在根视图全屏呈现：收起后刷新「收听至」。
        .onReceive(AudioBookSessionStore.shared.$isFullPlayerPresented.removeDuplicates().dropFirst()) { presented in
            guard !presented, viewModel.supportsAudioPlayer else { return }
            Task { await viewModel.refreshReadingProgress() }
        }
        .onChangeCompat(of: viewModel.lastCompletedSwitch) { prepared in
            // 漫画换源闭环：新源提交成功后，用新 context 重建漫画 session。
            // Bootstrap 侧按 bookID 变化丢弃旧 VM/autosave 并按 ComicProgressMigration
            // 恢复 mappedChapter 位置；旧 session 已在换源入口冻结，不会写回旧书。
            guard let prepared, BookSourceKind.isComic(viewModel.currentSourceType) else { return }
            if let onSourceSwitchCompleted {
                onSourceSwitchCompleted(prepared)
                return
            }
            let nextReader = ComicReaderBootstrapView.switchedContext(from: prepared)
            if mediaCatalogPresentation != nil {
                mediaCatalogReader = .comic(nextReader)
            } else {
                activeReader = .comic(nextReader)
            }
        }
        .compatibleNavigationDestination(item: $mediaCatalogPresentation) { source in
            mediaCatalog { chapter in
                beginReading(at: chapter) { mediaCatalogReader = $0 }
            }
            .compatibleReaderDestination(item: $mediaCatalogReader, usesFullScreenCover: readerUsesFullScreenCover) { presentation in
                fullScreenReaderIfNeeded(
                    readerDestination(presentation) {
                        mediaCatalogReader = nil
                    }
                )
            }
            .appZoomDestination(id: source, in: catalogTransitionNamespace)
        }
        .compatibleReaderDestination(item: $activeReader, usesFullScreenCover: readerUsesFullScreenCover) { presentation in
            fullScreenReaderIfNeeded(readerDestination(presentation) { activeReader = nil })
        }
        .compatibleNavigationDestination(item: $sourceSwitchPresentation) { _ in
            sourceSwitchPage
        }
        .compatibleNavigationDestination(item: $activeAuthorSearch) { presentation in
            if let authorSearchFactory {
                authorSearchFactory(presentation.author)
                    .id(presentation.id)
            }
        }
        .onDisappear { cancelInlineEditing() }
        .pageLifecycleLog("BookDetailView") {
            "bookID=\(viewModel.bookID) loading=\(viewModel.isLoading) hasDetail=\(viewModel.detail != nil)"
        }
    }

    // MARK: - 新版「纸墨」详情页（参考墨卷 / 微信读书）

    /// 墨绿主操作色（参考图里的「继续阅读」）。
    /// 纸墨详情页的墨绿；灯下换成陶土色（全 App 只有一个强调色）。
    private static var inkGreen: Color { BookDetailAppearanceKind.active.primaryActionColor }
    /// 详情页外观，取值见 AppComponentAppearanceKinds.swift。
    private var appearance: BookDetailAppearanceKind { BookDetailAppearanceKind.active }
    /// 平纸、发丝线、系统字体标题，不铺卡片、不画色雾和彩色投影（灯下）。
    private var flat: Bool { appearance.usesFlatPaper }
    /// 顶栏按钮是半透明圆片（灯下）。
    private var roundTopBar: Bool { appearance.usesCircularTopBarButtons }

    /// 封面模糊作底；封面在左，右侧标签 + 大号系统字体书名 + 作者；下面主按钮、进度、
    /// 三栏数据、简介、书源、目录。所有操作与经典完全一致。
    private var inkContent: some View {
        ZStack(alignment: .top) {
            ScrollView {
                if let detail = viewModel.displayDetail {
                    if appearance.usesSpreadCoverHero {
                        yelanHero(detail: detail)
                            .background(alignment: .top) { yelanAmbient(detail: detail) }
                    } else if appearance.usesCenteredCoverHero { dengxiaHero(detail: detail) }
                    VStack(alignment: .leading, spacing: 16) {
                        if !appearance.usesCenteredCoverHero && !appearance.usesSpreadCoverHero {
                            inkHero(detail: detail)
                            detailActions
                        }
                        if viewModel.detail != nil {
                            if let list = viewModel.chapterListViewModel {
                                InkDetailReadingProgress(list: list, progress: viewModel.currentProgress, accent: Self.inkGreen)
                            }
                            let statistics = BookStatisticsPresentation.items(from: detail.statistics)
                            if !statistics.isEmpty {
                                inkCard(title: "数据") {
                                    BookDetailStatisticsGrid(items: statistics)
                                }
                            }
                            inkCard(title: "简介") {
                                inkIntro(detail: detail)
                            }
                            if !isLocalBook { inkSourceRow(detail: detail) }
                            if viewModel.isInBookshelf, !isLocalBook {
                                inkCard(title: "更新设置") { bookshelfSettingsSection }
                            }
                            inkCatalogBlock(detail: detail)
                            if viewModel.isLoading {
                                HStack(spacing: AppSpacing.small) {
                                    ProgressView().controlSize(.small)
                                    Text("正在刷新数据…")
                                        .appFont(size: 13, weight: .medium)
                                        .foregroundStyle(InkPaper.inkSecondary)
                                }
                                .frame(maxWidth: .infinity)
                            }
                        } else {
                            initialDetailLoadingIndicator
                        }
                    }
                    .padding(.horizontal, flat ? 16 : 20)
                    .padding(.top, flat ? 26 : 0)
                    .padding(.bottom, 30)
                    .appReadableWidth()
                    .background(alignment: .top) {
                        if appearance.showsCoverBackdrop { inkBackdrop(detail: detail) }
                    }
                } else if let errorMessage = viewModel.errorMessage {
                    detailErrorStateView(message: errorMessage)
                        .padding(.top, 80)
                }
            }
            .ignoresSafeArea(.container, edges: appearance.usesSpreadCoverHero ? .top : [])
            inkTopBar
        }
        .background { if appearance.usesPaperBackdrop { DengxiaBackdrop() } }
    }

    private var initialDetailLoadingIndicator: some View {
        HStack(spacing: AppSpacing.small) {
            ProgressView().controlSize(.small)
            Text("正在加载书籍详情…")
                .appFont(size: 13, weight: .medium)
        }
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity)
        .padding(.vertical, AppSpacing.compact)
    }

    // MARK: 夜阑详情顶部（封面铺开）

    /// 可见的铺开区域高度；封面图比它高一截，裁切锚点偏上，主体不被裁掉。
    private let yelanSpreadHeroHeight: CGFloat = 360
    private let yelanSpreadCoverHeight: CGFloat = 452

    /// 封面保持固定的可见高度，书名和作者按内容高度撑开操作区。
    private func yelanHero(detail: BookDetailModel) -> some View {
        VStack(spacing: 8) {
            ZStack(alignment: .top) {
                GeometryReader { proxy in
                    ZStack(alignment: .top) {
                        yelanSpreadCover(detail: detail, width: proxy.size.width)
                        LinearGradient(colors: [Color.black.opacity(0.42), .clear],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: 110)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                    .mask(yelanSpreadMask)
                }
                .frame(height: yelanSpreadHeroHeight)

                LinearGradient(
                    colors: [.clear, .black.opacity(heroTitleScrim), .black.opacity(heroTitleScrim), .clear],
                    startPoint: .top, endPoint: .bottom
                )
                .frame(height: 150)
                .blur(radius: 22)
                .offset(y: 216)
                .allowsHitTesting(false)
                .accessibilityHidden(true)

                VStack(spacing: 10) {
                    Text(detail.displayTitle)
                        .appFont(size: 32, weight: .heavy)
                        .foregroundStyle(YelanStyle.heroText)
                        .multilineTextAlignment(.center)
                        .modifier(AppTitleSafeRange(
                            text: detail.displayTitle,
                            designSize: 32,
                            weight: .heavy,
                            preferredLines: appearance.titlePreferredLines,
                            scaleFloor: appearance.titleScaleFloor
                        ))
                        .shadow(color: .black.opacity(0.62), radius: 26, x: 0, y: 2)
                        .accessibilityIdentifier("detail.yelan.title")
                        .modifier(titleAction(size: 32, weight: .heavy, color: YelanStyle.heroText, alignment: .center))
                    yelanMetaRow(detail: detail)
                }
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 22)
                .padding(.top, 262)
            }
            detailActions
                .padding(.horizontal, 20)
        }
    }

    private func yelanSpreadCover(detail: BookDetailModel, width: CGFloat) -> some View {
        let image = DecodedCoverImageView(
            sourceID: detail.sourceID,
            coverURL: detail.cover,
            localPath: viewModel.customCoverLocalPath,
            width: width,
            height: yelanSpreadCoverHeight,
            cornerRadius: 0,
            showsSpine: false
        ) {
            YelanDefaultCoverView(seed: detail.sourceID + detail.title, width: width, height: yelanSpreadCoverHeight)
        }
        .frame(width: width, height: yelanSpreadHeroHeight, alignment: .top)
        .clipped()
        .accessibilityHidden(true)

        return interactiveDetailCover { image }
            .bookCoverAnchor(detailCoverAnchorID)
    }

    /// 书名区压暗强度：日间封面偏亮，要多补一点；夜间已经有暗色雾。
    private var heroTitleScrim: Double { colorScheme == .dark ? 0.16 : 0.3 }

    /// 封面向下溶解：上 58% 不透明，之后逐渐透明，底部完全化进页面。
    private var yelanSpreadMask: some View {
        LinearGradient(
            stops: [
                .init(color: .black, location: 0),
                .init(color: .black, location: 0.58),
                .init(color: .black.opacity(0.62), location: 0.76),
                .init(color: .black.opacity(0.2), location: 0.92),
                .init(color: .clear, location: 1)
            ],
            startPoint: .top, endPoint: .bottom
        )
    }

    /// 铺开封面后面的封面色雾：模糊后的封面，上浓下淡，封面溶解下来正好接上。
    private func yelanAmbient(detail: BookDetailModel) -> some View {
        GeometryReader { proxy in
            DecodedCoverImageView(
                sourceID: detail.sourceID,
                coverURL: detail.cover,
                localPath: viewModel.customCoverLocalPath,
                width: proxy.size.width,
                height: 520,
                cornerRadius: 0,
                showsSpine: false
            ) {
                YelanDefaultCoverView(
                    seed: detail.sourceID + detail.title,
                    width: proxy.size.width,
                    height: 520
                )
            }
            .frame(width: proxy.size.width, height: 520, alignment: .top)
            .blur(radius: 64)
            .saturation(1.7)
            .brightness(-0.38)
            .opacity(0.72)
            .mask(
                LinearGradient(colors: [.black, .black.opacity(0.62), .clear],
                               startPoint: .top, endPoint: .bottom)
            )
        }
        .frame(height: 520)
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func yelanMetaRow(detail: BookDetailModel) -> some View {
        let trimmedAuthor = detail.author?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let trailingParts = [
            inkCategoryText(detail: detail),
            inkStatusText(detail: detail),
            viewModel.item.wordCount?.nonEmptySingleLine
        ].compactMap { $0 }
        let authorQuery = authorSearchQuery(for: detail)

        Group {
            if trimmedAuthor.isEmpty && trailingParts.isEmpty {
                Text(" ")
            } else {
                HStack(spacing: 0) {
                    if !trimmedAuthor.isEmpty {
                        if let authorQuery {
                            Button {
                                openAuthorSearch(authorQuery)
                            } label: {
                                HStack(spacing: 2) {
                                    Text(trimmedAuthor)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .opacity(0.75)
                                }
                                .foregroundStyle(YelanStyle.accent)
                                .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(AppPressableButtonStyle())
                            .accessibilityLabel("搜索作者 \(authorQuery)")
                            .accessibilityIdentifier("detail.author.searchButton")
                        } else {
                            Text(trimmedAuthor)
                                .foregroundStyle(YelanStyle.accent)
                                .shadow(color: .black.opacity(0.35), radius: 4, y: 1)
                        }
                    }
                    if !trailingParts.isEmpty {
                        Text((trimmedAuthor.isEmpty ? "" : " · ") + trailingParts.joined(separator: " · "))
                    }
                }
            }
        }
        .appFont(size: 12.5, weight: .medium)
        .foregroundStyle(YelanStyle.heroSecondaryText)
        .lineLimit(1)
        .accessibilityIdentifier("detail.yelan.metadata")
    }

    private var canRead: Bool {
        viewModel.supportsTextReader || viewModel.supportsAudioPlayer || viewModel.supportsComicReader || viewModel.supportsVideoReader
    }

    private var readTitle: String {
        isOpeningReader ? "正在打开…"
            : (viewModel.supportsVideoReader ? "播放视频"
               : (viewModel.supportsAudioPlayer ? "开始收听"
                  : (viewModel.supportsComicReader ? "开始看漫画"
                     : (viewModel.currentProgress != nil ? "继续阅读" : "开始阅读"))))
    }

    /// 整本封面立在页面正中，带柔和投影；下面墨色系统字体书名、「作者 著」、
    /// 次要色标签，陶土色开始阅读 + 半透明白底加入书架。不裁封面、不压暗。
    private func dengxiaHero(detail: BookDetailModel) -> some View {
        let tags = [inkTags(detail: detail).prefix(2).joined(separator: " · "),
                    viewModel.item.wordCount?.nonEmptySingleLine].compactMap { $0 }.filter { !$0.isEmpty }
        let coverWidth: CGFloat = 164
        let coverHeight: CGFloat = 233
        // 书名列与操作按钮行同宽：长书名缩字或换行后，两侧仍留安全边距，不贴屏边。
        let heroHorizontalMargin: CGFloat = 24
        return VStack(spacing: 0) {
            interactiveDetailCover {
                DengxiaCover(sourceID: detail.sourceID, coverURL: detail.cover, localPath: viewModel.customCoverLocalPath, title: detail.displayTitle,
                             author: detail.author, width: coverWidth, height: coverHeight, cornerRadius: 7, shadow: false)
                    .modifier(DengxiaLiftedShadow())
                    .bookCoverAnchor(detailCoverAnchorID)
            }
            .padding(.top, 70)
            Text(detail.displayTitle)
                .kerning(2)
                .dengxiaTitle(size: 28, bold: true)
                .foregroundStyle(InkPaper.ink)
                .multilineTextAlignment(.center)
                .modifier(AppTitleSafeRange(
                    text: detail.displayTitle,
                    designSize: 28,
                    weight: .semibold,
                    kern: 2,
                    preferredLines: appearance.titlePreferredLines,
                    scaleFloor: appearance.titleScaleFloor
                ))
                .modifier(titleAction(size: 28, weight: .semibold, color: InkPaper.ink, alignment: .center, serif: true))
                .padding(.top, 26)
            authorNameView(
                displayText: "\(displayAuthorText(for: detail))　著",
                query: authorSearchQuery(for: detail),
                fontSize: 14,
                color: InkPaper.accent,
                chevronSize: 10,
                chevronOpacity: 0.65
            )
            .padding(.top, 6)
            if !tags.isEmpty {
                Text(tags.joined(separator: " · "))
                    .kerning(1)
                    .appFont(size: 12, weight: .medium)
                    .foregroundStyle(InkPaper.inkSecondary)
                    .lineLimit(1)
                    .padding(.top, 8)
            }
            detailActions
                .padding(.top, 22)
        }
        .padding(.horizontal, heroHorizontalMargin)
        .frame(maxWidth: .infinity)
    }

    /// 悬浮顶栏：左「‹ 返回」，右侧书评入口（如有）与圆形「⋯」更多菜单。
    private var inkTopBar: some View {
        HStack(spacing: 8) {
            UnifiedBackButton(
                title: roundTopBar ? nil : "返回",
                style: roundTopBar ? .glassmorphic : .standard,
                tint: roundTopBar ? nil : InkPaper.accent
            ) {
                dismiss()
            }
            .accessibilityIdentifier("detail.back.button")

            Spacer()

            if hasReviewsEntry {
                UnifiedToolButton(
                    icon: "text.bubble",
                    style: .glassmorphic
                ) {
                    openReviews()
                }
                .accessibilityLabel(reviewButtonTitle)
            }

            detailMoreMenu(glassmorphic: true)
        }
        .padding(.horizontal, 16)
        .padding(.top, 2)
    }

    /// PDF 与 EPUB 共用同一组三态标识；漫画项沿用改造前的 `detail.local.pdfComic`，外部脚本和 UI 测试不受影响。
    private func readingModeAccessibilityIdentifier(_ mode: LocalBookReadingMode) -> String {
        switch mode {
        case .auto: return "detail.local.pdfAuto"
        case .text: return "detail.local.pdfText"
        case .comic: return "detail.local.pdfComic"
        }
    }

    private func detailMoreMenu(glassmorphic: Bool) -> some View {
        Menu {
            if isLocalBook {
                if let book = viewModel.localBook, book.format != .txt, let onChooseLocalReadingMode {
                    let currentMode = LocalBookReadingMode.stored(bookID: book.id)
                    ForEach(LocalBookReadingMode.allCases) { mode in
                        Button {
                            onChooseLocalReadingMode(book, mode)
                        } label: {
                            Label(mode.title, systemImage: mode == currentMode ? "checkmark" : mode.symbolName)
                        }
                        .accessibilityIdentifier(readingModeAccessibilityIdentifier(mode))
                    }
                }
                Button {
                    openLocalInfoEditor()
                } label: {
                    Label("编辑书籍信息", systemImage: "square.and.pencil")
                }
                .accessibilityIdentifier("detail.local.editInfo")

                Button {
                    openLocalInfoMatcher()
                } label: {
                    Label("从书源匹配信息", systemImage: "text.magnifyingglass")
                }
                .accessibilityIdentifier("detail.local.matchInfo")
            } else {
                if let detail = viewModel.detail, let book = downloadBook(for: detail) {
                    Button {
                        container.downloadManagement.register(
                            book, detail: detail, chapters: viewModel.chapterListViewModel?.chapters ?? []
                        )
                        if let pushDownloadBook {
                            pushDownloadBook(book)
                        } else {
                            activeDownloadBook = book
                        }
                    } label: {
                        Label("下载管理", systemImage: "arrow.down.circle")
                    }
                    .accessibilityIdentifier("detail.downloadManagement.menuItem")
                }
                Section("书源阅读模式") {
                    ForEach(BookReadingModeOverride.allCases) { mode in
                        Toggle(isOn: .radio(isOn: viewModel.readingModeOverride == mode) {
                            guard viewModel.readingModeOverride != mode else { return }
                            Task {
                                await viewModel.setReadingModeOverride(mode)
                                bookshelfNotice = mode == .auto
                                    ? String(localized: "当前书源已恢复自动识别")
                                    : String(localized: "当前书源已切换为\(mode.title)模式")
                            }
                        }) {
                            Text(mode.title)
                        }
                        .accessibilityIdentifier("detail.readingMode.\(mode.rawValue)")
                    }
                }
            }
        } label: {
            Image(systemName: glassmorphic ? "ellipsis" : "ellipsis.circle")
                .font(.system(size: 18, weight: glassmorphic ? .semibold : .medium))
                .foregroundStyle(glassmorphic ? InkPaper.ink : AppPalette.navigationTint)
                .frame(
                    width: glassmorphic ? 40 : nil,
                    height: glassmorphic ? 40 : nil,
                    alignment: .center
                )
                .frame(
                    minWidth: AppControlMetrics.minimumTouchTarget,
                    minHeight: AppControlMetrics.minimumTouchTarget
                )
                .appCircularTopBarButtonBackground(enabled: glassmorphic, interactive: true)
                .contentShape(Rectangle())
        }
        .accessibilityLabel("更多")
        .accessibilityIdentifier("detail.more.menu")
    }

    private func downloadBook(for detail: BookDetailModel) -> DownloadManagementBook? {
        let detailURL = detail.url ?? viewModel.item.detailUrl
        guard !autoPresentSourceSwitch, !detailURL.isEmpty,
              URLComponents(string: detailURL)?.fragment?.hasPrefix("bookWorld-") != true,
              viewModel.supportsTextReader || viewModel.supportsComicReader else { return nil }
        return DownloadManagementBook(
            sourceID: detail.sourceID,
            detailURL: detailURL,
            title: detail.displayTitle,
            bookID: viewModel.bookID,
            kind: viewModel.supportsComicReader ? .comic : .novel
        )
    }

    /// 封面在左；右侧从顶部起依次为：书名、作者、类别，各占一行。
    private func inkHero(detail: BookDetailModel) -> some View {
        HStack(alignment: .top, spacing: 18) {
            interactiveDetailCover {
                AppBookCoverView(
                    sourceID: detail.sourceID,
                    coverURL: detail.cover,
                    localPath: viewModel.customCoverLocalPath,
                    title: detail.title,
                    sourceType: viewModel.currentSourceType,
                    preset: appearance.heroCoverPreset
                )
                .bookCoverAnchor(detailCoverAnchorID)
                .shadow(color: .black.opacity(appearance.heroCoverShadowOpacity), radius: appearance.heroCoverShadowRadius, x: 0, y: appearance.heroCoverShadowY)
            }

            VStack(alignment: .leading, spacing: 8) {
                Text(detail.displayTitle)
                    .modifier(DetailTitleFont(dengxia: appearance.usesDengxiaTitleStyle))
                    .foregroundStyle(InkPaper.ink)
                    .modifier(AppTitleSafeRange(
                        text: detail.displayTitle,
                        designSize: appearance.usesDengxiaTitleStyle ? 25 : 28,
                        weight: appearance.usesDengxiaTitleStyle ? .semibold : .bold,
                        serif: !appearance.usesDengxiaTitleStyle,
                        scalesWithDynamicType: appearance.usesDengxiaTitleStyle,
                        preferredLines: appearance.titlePreferredLines,
                        scaleFloor: appearance.titleScaleFloor
                    ))
                    .modifier(titleAction(size: appearance.usesDengxiaTitleStyle ? 25 : 28, weight: .bold, color: InkPaper.ink, serif: true))
                authorNameView(
                    displayText: displayAuthorText(for: detail),
                    query: authorSearchQuery(for: detail),
                    fontSize: 15,
                    color: InkPaper.accent,
                    chevronSize: 10.5,
                    chevronOpacity: 0.65
                )
                if let category = inkCategoryText(detail: detail) {
                    Text(category)
                        .appFont(size: 13.5)
                        .foregroundStyle(InkPaper.inkSecondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.top, 62)
    }

    /// 类别（逗号、斜杠等分隔符拆开后用「 · 」连接），没有则为 nil。
    private func inkCategoryText(detail: BookDetailModel) -> String? {
        guard let category = detail.category else { return nil }
        let parts = category.components(separatedBy: CharacterSet(charactersIn: ",，|/、 "))
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        var seen = Set<String>()
        let unique = parts.filter { seen.insert($0).inserted }
        return unique.isEmpty ? nil : unique.joined(separator: " · ")
    }

    /// 连载 / 完本等状态提示；书源没给状态时为 nil。
    private func inkStatusText(detail: BookDetailModel) -> String? {
        guard let status = detail.status?.trimmingCharacters(in: .whitespacesAndNewlines), !status.isEmpty else {
            return nil
        }
        return status
    }

    /// 共享操作触发器：统一维护行为、禁用条件、长按菜单、导航与无障碍标识；外观由独立布局/标签组件提供。
    private func readingButton<Label: View>(
        @ViewBuilder label: (_ state: DetailReadingActionState) -> Label
    ) -> some View {
        let state = DetailReadingActionState(
            title: readTitle,
            canRead: canRead,
            isAudio: viewModel.supportsAudioPlayer
        )
        return Button {
            startReading()
        } label: {
            label(state)
        }
        .disabled(isOpeningReader || viewModel.detail == nil)
        .accessibilityLabel(Text(state.title))
        .accessibilityIdentifier("detail.startReading.button")
    }

    @ViewBuilder
    private func bookshelfButton<Label: View>(
        @ViewBuilder label: (_ state: DetailBookshelfActionState) -> Label
    ) -> some View {
        if !isLocalBook {
            let state = DetailBookshelfActionState(
                isInBookshelf: viewModel.isInBookshelf,
                title: bookshelfActionTitle
            )
            Button(action: toggleBookshelf) {
                label(state)
            }
            .disabled(viewModel.isBookshelfActionRunning || viewModel.detail == nil)
            .contextMenu { bookshelfDestinationActions }
            .accessibilityLabel(state.title)
            .accessibilityIdentifier(
                state.isInBookshelf
                    ? "detail.removeFromBookshelf.button"
                    : "detail.addToBookshelf.button"
            )
        }
    }

    @ViewBuilder
    private func heroCatalogButton<Label: View>(
        @ViewBuilder label: @escaping () -> Label
    ) -> some View {
        if let chapterListViewModel = viewModel.chapterListViewModel,
           viewModel.supportsTextReader || viewModel.supportsAudioPlayer || viewModel.supportsComicReader {
            catalogLink(chapterListViewModel, cornerRadius: 12) {
                label()
            }
            .disabled(waitingForPDFCatalog)
            .accessibilityLabel("目录")
            .accessibilityIdentifier("detail.hero.catalog.button")
        } else if viewModel.detail != nil, viewModel.supportsVideoReader {
            mediaCatalogButton(.inkButton, cornerRadius: 12) {
                label()
            }
            .accessibilityLabel("目录")
            .accessibilityIdentifier("detail.hero.catalog.button")
        }
    }

    /// 所有详情布局共用同一组触发器，各变体独立决定按钮外形、排列和位置。
    @ViewBuilder
    private var detailActions: some View {
        switch appearance {
        case .classic:
            BookDetailClassicActionBar(order: AppTheme.current.detailActionOrder) {
                bookshelfButton { state in
                    BookDetailClassicBookshelfLabel(state: state)
                }
            } reading: {
                readingButton { state in
                    BookDetailClassicReadingLabel(state: state)
                }
            }
            .buttonStyle(.plain)
        case .ink:
            BookDetailInkActionRow(order: AppTheme.current.detailActionOrder) {
                readingButton { state in
                    BookDetailInkReadingLabel(state: state, accent: Self.inkGreen)
                }
            } bookshelf: {
                bookshelfButton { state in
                    BookDetailInkBookshelfLabel(state: state, accent: Self.inkGreen)
                }
            } catalog: {
                heroCatalogButton {
                    BookDetailInkCatalogLabel()
                }
            }
            .buttonStyle(AppPressableButtonStyle())
        case .dengxia:
            BookDetailDengxiaActionRow(order: AppTheme.current.detailActionOrder) {
                readingButton { state in
                    BookDetailDengxiaReadingLabel(state: state)
                }
            } bookshelf: {
                bookshelfButton { state in
                    BookDetailDengxiaBookshelfLabel(state: state)
                }
            }
            .buttonStyle(AppPressableButtonStyle())
        case .yelan:
            BookDetailYelanActionRow(order: AppTheme.current.detailActionOrder) {
                readingButton { state in
                    BookDetailYelanReadingLabel(state: state)
                }
            } bookshelf: {
                bookshelfButton { state in
                    BookDetailYelanBookshelfLabel(state: state)
                }
            } catalog: {
                heroCatalogButton {
                    BookDetailYelanCatalogLabel()
                }
            }
            .buttonStyle(AppPressableButtonStyle())
        }
    }

    /// 书源一行：书源名 · 可用数量 · 切换 ›（整行可点，进入换源页）。
    private func inkSourceRow(detail: BookDetailModel) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Button {
                openSourceSwitchPage()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "globe.asia.australia")
                        .font(.system(size: 17, weight: .medium))
                        .foregroundStyle(Self.inkGreen)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(detail.sourceName)
                            .appFont(size: 16, weight: .semibold)
                            .foregroundStyle(InkPaper.ink)
                            .lineLimit(1)
                        Text(viewModel.isLoadingSources ? "正在查找其他书源…"
                             : (viewModel.availableSources.isEmpty ? "当前书源" : "可用 \(viewModel.availableSources.count + 1) 个书源"))
                            .appFont(size: 12.5)
                            .foregroundStyle(InkPaper.inkTertiary)
                    }
                    Spacer(minLength: 8)
                    HStack(spacing: 2) {
                        Text("切换")
                        Image(systemName: "chevron.right").font(.system(size: 11, weight: .bold))
                    }
                    .appFont(size: 14, weight: .medium)
                    .foregroundStyle(InkPaper.inkSecondary)
                }
                .padding(.horizontal, flat ? 0 : 18)
                .frame(minHeight: 64)
                .modifier(DetailSurface(dengxia: flat, padded: false))
                .contentShape(Rectangle())
            }
            .buttonStyle(AppPressableButtonStyle())
            .accessibilityLabel("书源：\(detail.sourceName)，切换书源")
            .accessibilityIdentifier("detail.switchSource.button")
            if let message = viewModel.unsupportedReaderMessage {
                Text(message)
                    .appFont(size: 13)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 4)
            }
        }
    }

    /// 顶部模糊封面色雾，向下渐隐到纸色。
    private func inkBackdrop(detail: BookDetailModel) -> some View {
        GeometryReader { proxy in
            AppBookCoverView(
                sourceID: detail.sourceID,
                coverURL: detail.cover,
                localPath: viewModel.customCoverLocalPath,
                title: detail.title,
                sourceType: viewModel.currentSourceType,
                preset: .custom(width: proxy.size.width + 80, height: 420, cornerRadius: 0)
            )
            .blur(radius: 50)
            .opacity(0.45)
            .frame(width: proxy.size.width + 80, height: 420)
            .offset(x: -40, y: -140)
            .mask(
                LinearGradient(colors: [.black, .black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 420)
                    .offset(y: -140)
            )
            .allowsHitTesting(false)
        }
        .frame(height: 280)
        .accessibilityHidden(true)
    }

    private func catalogLink<Label: View>(
        _ list: ChapterListViewModel, cornerRadius: CGFloat, @ViewBuilder label: @escaping () -> Label
    ) -> some View {
        AppZoomLink(cornerRadius: cornerRadius) {
            ChapterListView(
                viewModel: list,
                presentsReadersFullScreen: presentsReadersFullScreen,
                onOpenLocalChapter: viewModel.localBook.map { book in
                    { chapter in onOpenLocalReader?(book, chapter) }
                }
            )
        } label: { label() }
    }

    /// 媒体目录在旧系统用 sheet，支持缩放时由详情页持有导航，选章后可返回目录。
    private func mediaCatalogButton<Label: View>(
        _ source: MediaCatalogSource, cornerRadius: CGFloat, @ViewBuilder label: () -> Label
    ) -> some View {
        Button {
            cancelInlineEditing()
            if AppZoomTransition.isSupported {
                mediaCatalogPresentation = source
            } else {
                isMediaCatalogPresented = true
            }
        } label: {
            label().appZoomSource(id: source, in: catalogTransitionNamespace, cornerRadius: cornerRadius)
        }
    }

    private func mediaCatalog(onSelect: @escaping (ChapterItem) -> Void) -> some View {
        MediaCatalogSheet(
            fanjianMode: catalogConversionMode,
            currentChapterURL: viewModel.currentProgress?.chapterURL,
            currentChapterTitle: viewModel.currentProgress?.chapterTitle,
            load: { await viewModel.loadMediaCatalog() },
            onSelect: onSelect
        )
    }

    @ViewBuilder
    private func fullScreenReaderIfNeeded<Content: View>(_ content: Content) -> some View {
        if readerUsesFullScreenCover {
            CompatibleNavigationRoot { content }
        } else {
            content
        }
    }

    @ViewBuilder
    private func readerDestination(_ presentation: ActiveReader, onDismiss: @escaping () -> Void) -> some View {
        switch presentation {
        case .text(let vm):
            ReaderView(viewModel: vm)
                .environment(\.bookCloseAction, BookCloseAction { closeTextReader() })
                .environment(\.bookInteractiveCloseAction, BookInteractiveCloseAction(
                    canBegin: { BookOpenAnimator.shared.canBeginInteractiveClose(bookID: detailCoverAnchorID) },
                    begin: { BookOpenAnimator.shared.beginInteractiveClose(bookID: detailCoverAnchorID, onFinish: {
                        BookOpenAnimator.shared.forgetCover(bookID: detailCoverAnchorID)
                    }) },
                    update: { BookOpenAnimator.shared.updateInteractiveClose(progress: $0) },
                    finish: { BookOpenAnimator.shared.finishInteractiveClose() },
                    commit: {
                        BookOpenAnimator.shared.commitInteractiveClose {
                            var transaction = Transaction()
                            transaction.disablesAnimations = true
                            withTransaction(transaction) { activeReader = nil }
                        }
                    },
                    cancel: { BookOpenAnimator.shared.cancelInteractiveClose() }
                ))
        case .comic(let context):
            ComicReaderBootstrapView(
                context: context,
                container: container,
                onRequestSourceSwitch: { readerSourceSwitchPresentation = SourceSwitchPresentation() },
                onDismiss: onDismiss
            )
            .compatibleNavigationDestination(item: $readerSourceSwitchPresentation) { _ in
                sourceSwitchPage
            }
        case .video(let route):
            VideoReaderView(route: route)
        case .videoPlayer(let vm):
            VideoPlayerView(viewModel: vm)
        }
    }

    private var waitingForPDFCatalog: Bool {
        viewModel.localBook?.format == .pdf && viewModel.chapterListViewModel?.chapters.isEmpty != false
    }

    @ViewBuilder private var pdfCatalogStatus: some View {
        if viewModel.pdfCatalogFailed {
            Text("无法读取 PDF 目录，请检查原文件。")
        } else {
            ProgressView("正在读取 PDF 目录…")
        }
    }

    @ViewBuilder
    private func inkCatalogBlock(detail: BookDetailModel) -> some View {
        if waitingForPDFCatalog {
            inkCard(title: "目录") { pdfCatalogStatus }
        } else if let list = viewModel.chapterListViewModel,
           viewModel.supportsTextReader || viewModel.supportsAudioPlayer || viewModel.supportsComicReader {
            catalogLink(list, cornerRadius: 22) {
                InkDetailCatalogCard(list: list, progress: viewModel.currentProgress,
                                     latestTitle: detail.lastChapterTitle,
                                     conversionMode: catalogConversionMode,
                                     showsPages: viewModel.localBook?.format == .pdf)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("detail.catalog.button")
        } else {
            inkCard(title: "目录") { catalogSection(detail: detail) }
        }
    }

    /// 分类按常见分隔符拆成标签，再补上状态；最多四个。
    private func inkTags(detail: BookDetailModel) -> [String] {
        var tags: [String] = []
        if let category = detail.category {
            let separators = CharacterSet(charactersIn: ",，|/、 ")
            tags += category.components(separatedBy: separators)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
        }
        if let status = inkStatusText(detail: detail) {
            tags.append(status)
        }
        var seen = Set<String>()
        return Array(tags.filter { seen.insert($0).inserted }.prefix(4))
    }

    private func inkCard<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .modifier(DetailSectionTitleFont(dengxia: flat))
                .foregroundStyle(InkPaper.ink)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .modifier(DetailSurface(dengxia: flat, padded: true))
    }

    /// 简介默认四行，较长时可展开 / 收起。
    private func inkIntro(detail: BookDetailModel) -> some View {
        let text = introductionText(detail)
        let isLong = text.count > 90
        return VStack(alignment: .leading, spacing: 8) {
            Text(text)
                .modifier(DetailIntroFont(dengxia: flat))
                .foregroundStyle(flat ? InkPaper.ink.opacity(0.82) : InkPaper.inkSecondary)
                .lineSpacing(flat ? 8 : 5)
                .lineLimit(isIntroExpanded || !isLong ? nil : 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(introductionAction)
            if isLong && editingField != .introduction {
                introExpandButton(tint: Self.inkGreen)
            }
        }
    }

    /// 简介的展开 / 收起按钮：固定在简介内容右下角，经典与新版共用。
    private func introExpandButton(tint: Color) -> some View {
        // 整行可点：按钮铺满宽度、文字靠右，点这一行任何位置都触发展开/收起。
        Button {
            AppHaptics.light()
            withAnimation(reduceMotion ? nil : AppMotion.standard) { isIntroExpanded.toggle() }
        } label: {
            HStack(spacing: 3) {
                Text(isIntroExpanded ? "收起" : "展开全部")
                Image(systemName: isIntroExpanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 10, weight: .bold))
            }
            .appFont(size: 13, weight: .semibold)
            .foregroundStyle(tint)
            .frame(maxWidth: .infinity, minHeight: AppControlMetrics.minimumTouchTarget, alignment: .trailing)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppPressableButtonStyle())
    }

    private var topBar: some View {
        AppTopBar(title: "", showsBottomDivider: false) {
            AppBackButton(title: viewModel.detail?.sourceName) {
                dismiss()
            }
            .accessibilityIdentifier("detail.back.button")
        } trailing: {
            HStack(spacing: 4) {
                if hasReviewsEntry {
                    Button(action: openReviews) {
                        Label(reviewButtonTitle, systemImage: "text.bubble")
                            .appFont(size: 15)
                            .frame(minHeight: 44)
                    }
                    .accessibilityIdentifier(reviewContext == nil ? "detail.legado.reviews" : "detail.xbs.reviews")
                }

                detailMoreMenu(glassmorphic: false)
            }
        }
    }

    private func bookSummarySection(detail: BookDetailModel) -> some View {
        HStack(alignment: .top, spacing: 14) {
            interactiveDetailCover {
                AppBookCoverView(
                    sourceID: detail.sourceID,
                    coverURL: detail.cover,
                    localPath: viewModel.customCoverLocalPath,
                    title: detail.title,
                    sourceType: viewModel.currentSourceType,
                    preset: .detailHeader
                )
                .bookCoverAnchor(detailCoverAnchorID)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(detail.displayTitle)
                    .appFont(size: 18, weight: .semibold)
                    .foregroundStyle(.primary)
                    .modifier(AppTitleSafeRange(
                        text: detail.displayTitle,
                        designSize: 18,
                        weight: .semibold,
                        preferredLines: appearance.titlePreferredLines,
                        scaleFloor: appearance.titleScaleFloor
                    ))
                    .modifier(titleAction(size: 18, weight: .semibold, color: .primary))
                authorNameView(
                    displayText: displayAuthorText(for: detail),
                    query: authorSearchQuery(for: detail),
                    fontSize: 16,
                    color: XiangseStyle.accent,
                    chevronSize: 11,
                    chevronOpacity: 0.72
                )
                if let category = detail.category, !category.isEmpty {
                    Text(category)
                        .appFont(size: 13)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.top, 6)
        .padding(.bottom, AppSpacing.compact)
    }

    private func detailSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(title)
                .appFont(size: 16, weight: .semibold)
                .foregroundStyle(.primary)
            content()
        }
        .padding(.vertical, 14)
    }

    private var sourceSectionTitle: String {
        return "书源(\(max(1, viewModel.availableSources.count + 1))+)"
    }

    private func introductionText(_ detail: BookDetailModel) -> String {
        if let text = detail.desc, !text.isEmpty { return text }
        return isLocalBook ? "点击添加简介" : "暂无简介"
    }

    private func introSection(detail: BookDetailModel) -> some View {
        let text = introductionText(detail)
        let isLong = text.count > 90
        return VStack(alignment: .leading, spacing: 8) {
            Text(text)
                .appFont(size: 15)
                .foregroundStyle(.secondary)
                .lineSpacing(3)
                .lineLimit(isIntroExpanded || !isLong ? nil : 4)
                .frame(maxWidth: .infinity, alignment: .leading)
                .modifier(introductionAction)
            if isLong && editingField != .introduction {
                introExpandButton(tint: XiangseStyle.accent)
            }
        }
    }

    private func sourceSection(detail: BookDetailModel) -> some View {
        VStack(alignment: .leading, spacing: AppSpacing.small) {
            if viewModel.isLoadingSources {
                Text("当前书源：\(detail.sourceName)")
                    .appFont(size: 15)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            if let message = viewModel.unsupportedReaderMessage {
                Text(message)
                    .appFont(size: 13)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if viewModel.isLoadingSources {
                HStack(spacing: AppSpacing.small) {
                    ProgressView()
                        .controlSize(.small)
                    Text("正在读取书源信息…")
                        .appFont(size: 14)
                        .foregroundStyle(.secondary)
                }
            } else {
                Button {
                    openSourceSwitchPage()
                } label: {
                    detailNavigationRow(
                        title: "切换书源",
                        subtitle: "当前书源：\(detail.sourceName)",
                        trailing: viewModel.availableSources.isEmpty ? nil : "可用 \(viewModel.availableSources.count + 1) 个"
                    )
                }
                .buttonStyle(AppRowHighlightButtonStyle())
                .accessibilityIdentifier("detail.switchSource.button")
            }
        }
    }

    private var bookshelfSettingsSection: some View {
        VStack(alignment: .leading, spacing: AppSpacing.compact) {
            Toggle(isOn: Binding(
                get: { viewModel.bookExtra?.stopUpdate ?? false },
                set: { value in
                    Task {
                        await viewModel.setStopUpdate(value)
                    }
                }
            )) {
                Text("停止更新本书")
                    .appFont(size: 15)
                    .foregroundStyle(.primary)
            }
            .toggleStyle(.switch)
        }
    }

    private func catalogSection(detail: BookDetailModel) -> some View {
        let convertedLastChapter = detail.lastChapterTitle.flatMap { $0.isEmpty ? nil : convertedCatalogText($0) }
        let showsLastChapterInCatalogButton =
            ((viewModel.supportsTextReader || viewModel.supportsAudioPlayer)
                && viewModel.chapterListViewModel != nil
                && !waitingForPDFCatalog)
            || viewModel.supportsComicReader
            || viewModel.supportsVideoReader

        return VStack(alignment: .leading, spacing: AppSpacing.small) {
            if waitingForPDFCatalog {
                pdfCatalogStatus
            } else if viewModel.localBook?.format == .pdf, let list = viewModel.chapterListViewModel {
                Text("共 \(list.chapters.count) 页").appFont(size: 15).foregroundStyle(.secondary)
            } else if let lastChapter = convertedLastChapter {
                if !showsLastChapterInCatalogButton {
                    Text(lastChapter)
                        .appFont(size: 15)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            } else {
                Text("无目录信息")
                    .appFont(size: 15)
                    .foregroundStyle(.secondary)
            }
            if let progress = viewModel.currentProgress {
                Text("\(viewModel.supportsAudioPlayer ? "收听至" : "阅读至")：\(convertedCatalogText(progress.chapterTitle))")
                    .appFont(size: 15)
                    .foregroundStyle(.secondary)
            }
            if viewModel.supportsTextReader || viewModel.supportsAudioPlayer || viewModel.supportsComicReader {
                if let chapterListViewModel = viewModel.chapterListViewModel, !waitingForPDFCatalog {
                    catalogLink(chapterListViewModel, cornerRadius: BookDetailAppearanceKind.active.usesInkLayout ? 14 : 10) {
                        detailNavigationRow(
                            title: "查看所有目录",
                            subtitle: convertedLastChapter
                        )
                    }
                    .buttonStyle(AppRowHighlightButtonStyle())
                    .accessibilityIdentifier("detail.catalog.button")
                } else if !waitingForPDFCatalog {
                    Text("目录准备中…")
                        .appFont(size: 15)
                        .foregroundStyle(.secondary)
                }
            } else if viewModel.supportsVideoReader {
                let rowRadius: CGFloat = BookDetailAppearanceKind.active.usesInkLayout ? 14 : 10
                mediaCatalogButton(.classicRow, cornerRadius: rowRadius) {
                    detailNavigationRow(
                        title: "查看所有目录",
                        subtitle: convertedLastChapter
                    )
                }
                .buttonStyle(AppRowHighlightButtonStyle())
                .accessibilityIdentifier("detail.catalog.button")
            } else {
                Button {
                    showTip(viewModel.unsupportedReaderMessage ?? "当前书源类型暂不支持目录阅读。")
                } label: {
                    detailNavigationRow(
                        title: "查看所有目录",
                        subtitle: viewModel.unsupportedReaderMessage ?? "当前书源类型暂不支持目录阅读。",
                        showsChevron: false
                    )
                }
                .buttonStyle(AppRowHighlightButtonStyle())
            }
        }
    }

    private func detailNavigationRow(
        title: String,
        subtitle: String? = nil,
        trailing: String? = nil,
        showsChevron: Bool = true
    ) -> some View {
        HStack(spacing: 10) {
            AppAdaptivePair {
                VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                    Text(title)
                        .appFont(size: 15, weight: .semibold)
                        .foregroundStyle(.primary)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .appFont(size: 13)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
            } second: {
                if let trailing, !trailing.isEmpty {
                    Text(trailing)
                        .appFont(size: 13)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
            }
            .multilineTextAlignment(.leading)

            if showsChevron {
                Image(systemName: "chevron.forward")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .padding(.horizontal, AppSpacing.compact)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, minHeight: 50, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: BookDetailAppearanceKind.active.usesInkLayout ? 14 : 10, style: .continuous)
                .fill(InkPaper.fieldFill)
        )
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var bookshelfDestinationActions: some View {
        let groups = BookshelfCustomGroups.decode(bookshelfGroupsJSON)
        if !isLocalBook, !viewModel.isInBookshelf, !groups.isEmpty {
            Button("默认书架") { updateBookshelf(addingTo: .primary) }
            ForEach(groups) { group in
                Button(group.name) { updateBookshelf(addingTo: .custom(group.id)) }
            }
        }
    }

    private func openCoverPicker() {
        guard viewModel.detail != nil else {
            bookshelfNotice = String(localized: "书籍详情还在加载，请稍后再更换封面")
            return
        }
        cancelInlineEditing()
        sourcePickerMode = .cover
    }

    private func applyCustomCover(_ data: Data?) async throws {
        let result = await viewModel.updateCustomCover(data) {
            enqueueBookshelfAddedEventIfNeeded()
        }
        if let coverError = result.coverError {
            if coverError is CancellationError { throw coverError }
            throw LocalBookImportError.invalid(result.userFacingErrorMessage ?? coverError.localizedDescription)
        }
        guard result.didUpdateCover else { return }
        if data == nil {
            bookshelfNotice = String(localized: "已恢复原封面")
        } else if result.addedToBookshelf {
            bookshelfNotice = String(localized: "已加入书架并更新书籍封面")
        } else {
            bookshelfNotice = String(localized: "已更新书籍封面")
        }
    }

    private func enqueueBookshelfAddedEventIfNeeded() {
        guard viewModel.isInBookshelf, let source = legadoContentSource else { return }
        container.legadoAccessActionService.enqueueBookshelfEvent(.addBookShelf, source: source, book: legadoContentBook)
    }

    private func openLocalInfoEditor() {
        guard viewModel.isInBookshelf, isLocalBook else { return }
        cancelInlineEditing()
        showsLocalInfoEditor = true
    }

    private func openLocalInfoMatcher() {
        guard viewModel.isInBookshelf, isLocalBook else { return }
        cancelInlineEditing()
        sourcePickerMode = .localInfo
    }

    private func openSourceSwitchPage() {
        cancelInlineEditing()
        sourceSwitchPresentation = SourceSwitchPresentation()
    }

    /// 进入其他页面或离开本页前，取消未保存的内联编辑（书名/简介）并收起编辑窗口，避免回来仍停在编辑态。
    private func cancelInlineEditing() {
        guard let field = editingField else { return }
        editingField = nil
        editorScroll.end(field)
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
    }

    /// 加入 / 移出书架（经典与新版底栏共用）。
    private func toggleBookshelf() {
        updateBookshelf(addingTo: nil)
    }

    private func updateBookshelf(addingTo destination: BookshelfShelfSelection?) {
        guard !isLocalBook else { return }
        Task {
            container.logger.log(
                "bookshelf button tapped bookID=\(viewModel.bookID) inShelf=\(viewModel.isInBookshelf) detailLoaded=\(viewModel.detail != nil)",
                category: "bookshelf"
            )
            let succeeded: Bool
            if viewModel.isInBookshelf {
                succeeded = await viewModel.removeFromBookshelf()
            } else {
                succeeded = await viewModel.addToBookshelf(destination: destination)
            }
            container.logger.log(
                "bookshelf button finished bookID=\(viewModel.bookID) succeeded=\(succeeded) inShelf=\(viewModel.isInBookshelf) error=\(viewModel.errorMessage ?? "nil")",
                category: "bookshelf"
            )
            guard succeeded else { return }
            bookshelfNotice = viewModel.isInBookshelf ? String(localized: "已加入书架") : String(localized: "已移出书架")
            enqueueBookshelfAddedEventIfNeeded()
        }
    }

    private var hasReviewsEntry: Bool {
        reviewContext != nil || (viewModel.detail != nil && legadoContentSource?.hasContentCustomButton == true)
    }

    private var reviewButtonTitle: String {
        if reviewContext != nil || legadoContentSource.map(ShushanLoginProfile.isV6) == true {
            return String(localized: "书评")
        }
        return String(localized: "书源功能")
    }

    private var legadoContentBook: [String: String] {
        [
            "bookUrl": viewModel.detail?.url ?? viewModel.item.detailRequestUrl ?? viewModel.item.detailUrl,
            "name": viewModel.detail?.bookName ?? viewModel.item.bookName,
            "author": viewModel.detail?.author ?? viewModel.item.author ?? "",
            "coverUrl": viewModel.detail?.cover ?? viewModel.item.cover ?? "",
            "tocUrl": viewModel.detail?.chapterListUrl ?? ""
        ]
    }

    private func openReviews() {
        if reviewContext != nil {
            cancelInlineEditing()
            isReviewSheetPresented = true
            return
        }
        guard !isOpeningSourceReviews, let source = legadoContentSource else { return }
        let service = container.legadoAccessActionService
        let book = legadoContentBook
        let failure = ShushanLoginProfile.isV6(source)
            ? String(localized: "暂时无法打开书评") : String(localized: "暂时无法打开书源功能")
        isOpeningSourceReviews = true
        Task {
            defer { isOpeningSourceReviews = false }
            let handled = (try? await Task.detached(priority: .userInitiated) {
                try service.performContentEvent(.clickCustomButton, source: source, book: book)
            }.value) == true
            if !handled { showTip(failure) }
        }
    }

    /// 详情页自己的「切换书源」和本页打开的漫画阅读器里的「换源」共用同一个换源页。
    private var sourceSwitchPage: some View {
        SourceSwitchPage(
            sources: viewModel.availableSources,
            unmatchedSources: viewModel.unmatchedAlternativeSources,
            retryingSourceID: viewModel.retryingSourceID,
            currentSourceID: viewModel.detail?.sourceID ?? viewModel.item.sourceID,
            currentSourceName: viewModel.detail?.sourceName,
            currentSourceType: viewModel.currentSourceType,
            isLoading: viewModel.isLoadingSources,
            progress: viewModel.sourceSearchProgress,
            errorMessage: viewModel.sourceSearchErrorMessage ?? viewModel.errorMessage,
            conflict: $viewModel.sourceSwitchConflict,
            onOpenExisting: { conflict in
                await viewModel.openExistingTargetBook(conflict)
            },
            onForceOverwrite: { conflict in
                await viewModel.forceSwitchToSource(conflict)
            },
            onSelect: { source in
                await viewModel.switchToSource(source)
            },
            onRetry: {
                await viewModel.loadAvailableSources(forceRefresh: true)
            },
            onStop: { viewModel.cancelAlternativeSourceSearch() },
            onDisable: { source in
                (try? await viewModel.disableAlternativeSource(source)) != nil
            },
            onDisableUnmatched: { item in
                (try? await viewModel.disableAlternativeSource(sourceID: item.sourceID)) != nil
            },
            onRate: { source, score in viewModel.rateAlternativeSource(source, score: score) },
            onLoginSource: { sourceID, preferredURL in
                SourceSwitchAuthLauncher.openLogin(
                    sourceID: sourceID,
                    preferredURL: preferredURL,
                    dependencies: container.sourceSwitchAuthDependencies,
                    onMessage: { message in showTip(message) },
                    onCompleted: {
                        if !viewModel.isLoadingSources,
                           viewModel.unmatchedAlternativeSources.contains(where: { $0.sourceID == sourceID }) {
                            await viewModel.retryUnmatchedAlternativeSource(sourceID: sourceID)
                        } else {
                            await viewModel.loadAvailableSources(forceRefresh: true)
                        }
                    }
                )
            },
            onOpenOriginWebPage: { sourceID, preferredURL in
                SourceSwitchAuthLauncher.openOriginWebPage(
                    sourceID: sourceID,
                    preferredURL: preferredURL,
                    dependencies: container.sourceSwitchAuthDependencies,
                    onMessage: { message in showTip(message) },
                    onDisableSource: {
                        try await viewModel.disableAlternativeSource(sourceID: sourceID)
                    },
                    onCompleted: {
                        if !viewModel.isLoadingSources,
                           viewModel.unmatchedAlternativeSources.contains(where: { $0.sourceID == sourceID }) {
                            await viewModel.retryUnmatchedAlternativeSource(sourceID: sourceID)
                        } else {
                            await viewModel.loadAvailableSources(forceRefresh: true)
                        }
                    }
                )
            },
            onRetryUnmatchedSource: { item in
                if viewModel.isLoadingSources {
                    showTip("正在搜索全部书源，请稍候或先点击停止")
                } else {
                    Task {
                        await viewModel.retryUnmatchedAlternativeSource(sourceID: item.sourceID)
                    }
                }
            }
        )
        .task {
            await viewModel.loadSourceSwitchPage()
        }
    }

    /// The same prepared cover also serves the back button and trial-exit
    /// confirmation; the original route remains the fallback when unavailable.
    private func closeTextReader() -> Bool {
        guard case .text? = activeReader else { return false }
        let anchorID = detailCoverAnchorID
        return BookOpenAnimator.shared.close(bookID: anchorID, pop: {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { activeReader = nil }
        }, onFinish: {
            BookOpenAnimator.shared.forgetCover(bookID: anchorID)
        })
    }

    /// 开始阅读：按书源类型选择阅读器（经典与新版底栏共用）。
    /// - Parameter chapter: 漫画/视频目录里点选的项；nil 时按进度或首章。
    private func startReading(at chapter: ChapterItem? = nil) {
        beginReading(at: chapter) { activeReader = $0 }
    }

    private func beginReading(at chapter: ChapterItem?, assignReader: @escaping (ActiveReader) -> Void) {
        cancelInlineEditing()
        if let onResumeReading {
            onResumeReading(chapter)
            return
        }
        if let localBook = viewModel.localBook {
            onOpenLocalReader?(localBook, chapter)
            return
        }
                    Task {
                        guard !isOpeningReader else { return }
                        guard viewModel.supportsTextReader || viewModel.supportsAudioPlayer || viewModel.supportsComicReader || viewModel.supportsVideoReader else {
                            actionTipMessage = viewModel.unsupportedReaderMessage ?? "当前书源类型暂不支持阅读。"
                            showActionTips = true
                            return
                        }
                        isOpeningReader = true
                        defer { isOpeningReader = false }
                        // 聚合源的书可能由目录脚本标成听书：先确定类型再选阅读器。
                        await viewModel.resolveRuntimeMediaTypeBeforeOpening()
                        if viewModel.supportsVideoReader {
                            let source = try? await viewModel.sourceRepository.resolveBookSource(
                                alias: viewModel.detail?.sourceID ?? viewModel.item.sourceID
                            )
                            let route = VideoReaderRoute(
                                title: viewModel.detail?.displayTitle ?? viewModel.item.bookName,
                                sourceURL: viewModel.detail?.url ?? (viewModel.item.url ?? viewModel.item.detailUrl),
                                baseURL: source?.normalized.sourceUrl,
                                coverURL: viewModel.detail?.cover,
                                sourceKey: source?.cookiePartitionKey
                            )
                            // 有选集就原生播放；目录取不到时退回网页。
                            if let playerVM = await viewModel.makeVideoPlayerViewModel(webFallback: route, startingAt: chapter) {
                                assignReader(.videoPlayer(playerVM))
                            } else if let route {
                                assignReader(.video(route))
                            } else {
                                showTip("当前视频书源没有可打开的详情地址。")
                            }
                        } else if viewModel.supportsAudioPlayer {
                            if let playerVM = await viewModel.makeAudioPlayerViewModel(startingAt: chapter) {
                                container.logger.log(
                                    "reader seed \(viewModel.lastSeedDiagnostic ?? "nil")",
                                    category: "reader"
                                )
                                // 有声书统一由根视图全屏呈现，详情页不再推播放页。
                                AudioBookSessionStore.shared.presentFullPlayer(
                                    with: playerVM,
                                    switchingToSelectedChapter: chapter != nil
                                )
                            } else {
                                container.logger.log(
                                    "reader seed blocked \(viewModel.lastSeedDiagnostic ?? "nil") error=\(viewModel.errorMessage ?? "nil")",
                                    category: "reader"
                                )
                                showTip(
                                    viewModel.errorMessage ?? "暂时无法进入阅读，请稍后重试。",
                                    allowAuthRetry: viewModel.accessFailure?.kind == .authentication
                                )
                            }
                        } else if viewModel.supportsComicReader {
                            if let context = await viewModel.makeComicLaunchContext(startingAt: chapter) {
                                container.logger.log(
                                    "reader seed \(viewModel.lastSeedDiagnostic ?? "nil")",
                                    category: "reader"
                                )
                                assignReader(.comic(context))
                            } else {
                                container.logger.log(
                                    "reader seed blocked \(viewModel.lastSeedDiagnostic ?? "nil") error=\(viewModel.errorMessage ?? "nil")",
                                    category: "reader"
                                )
                                showTip(
                                    viewModel.errorMessage ?? "暂时无法进入阅读，请稍后重试。",
                                    allowAuthRetry: viewModel.accessFailure?.kind == .authentication
                                )
                            }
                        } else if let readerVM = await viewModel.makeReaderViewModel(startingAt: chapter) {
                            container.logger.log(
                                "reader seed \(viewModel.lastSeedDiagnostic ?? "nil")",
                                category: "reader"
                            )
                            container.logger.log(
                                "reader present mode=\(readerUsesFullScreenCover ? "fullScreenCover" : "push") chapters=\(readerVM.chapters.count)",
                                category: "reader"
                            )
                            let anchorID = detailCoverAnchorID
                            let animated = BookOpenAnimator.shared.open(
                                bookID: anchorID,
                                appearanceBookID: ReaderBookAppearanceScope.onlineBookID(readerVM.bookID)
                            ) {
                                var transaction = Transaction()
                                transaction.disablesAnimations = true
                                withTransaction(transaction) { assignReader(.text(readerVM)) }
                            }
                            if !animated {
                                assignReader(.text(readerVM))
                            }
                        } else {
                            container.logger.log(
                                "reader seed blocked \(viewModel.lastSeedDiagnostic ?? "nil") error=\(viewModel.errorMessage ?? "nil")",
                                category: "reader"
                            )
                            showTip(
                                viewModel.errorMessage ?? "暂时无法进入阅读，请稍后重试。",
                                allowAuthRetry: viewModel.accessFailure?.kind == .authentication
                            )
                        }
                    }
    }

    private var bookshelfActionTitle: String {
        if viewModel.detail == nil {
            return "加载中…"
        }
        if viewModel.isBookshelfActionRunning {
            return "处理中…"
        }
        return viewModel.isInBookshelf ? "移出书架" : "加入书架"
    }

    private var separator: some View {
        Divider()
    }

    private func detailErrorStateView(message: String) -> some View {
        AppPageStateView(
            kind: .error,
            title: "书籍详情加载失败",
            message: message,
            actionTitle: "重试",
            action: {
                Task { await viewModel.load(suppressCachedRefreshError: false) }
            },
            secondaryActionTitle: viewModel.accessFailure?.kind == .authentication ? "登录后重试" : nil,
            secondaryAction: viewModel.accessFailure?.kind == .authentication ? {
                presentAuthLoginForDetail(reason: message)
            } : nil
        )
    }

    private func showTip(_ message: String, allowAuthRetry: Bool = false) {
        actionTipAllowsAuthRetry = allowAuthRetry
        actionTipAllowsCatalogRecovery = viewModel.hasTextCatalogFailure && message == viewModel.errorMessage
        actionTipMessage = message
        showActionTips = true
    }

    private func displayAuthorText(for detail: BookDetailModel) -> String {
        let trimmed = (detail.author ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "未知作者" : trimmed
    }

    private func authorSearchQuery(for detail: BookDetailModel) -> String? {
        guard authorSearchFactory != nil else { return nil }
        return SearchBooksUseCase.searchableAuthorQuery(detail.author)
    }

    private func openAuthorSearch(_ author: String) {
        guard activeAuthorSearch == nil, activeReader == nil, sourceSwitchPresentation == nil else { return }
        cancelInlineEditing()
        activeAuthorSearch = AuthorSearchPresentation(author: author)
    }

    @ViewBuilder
    private func authorNameView(
        displayText: String,
        query: String?,
        fontSize: CGFloat,
        weight: Font.Weight = .regular,
        color: Color,
        chevronSize: CGFloat,
        chevronOpacity: Double
    ) -> some View {
        if let query {
            Button {
                openAuthorSearch(query)
            } label: {
                HStack(spacing: 3) {
                    Text(displayText)
                        .appFont(size: fontSize, weight: weight)
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.system(size: chevronSize, weight: .semibold))
                        .opacity(chevronOpacity)
                }
                .foregroundStyle(color)
                .contentShape(Rectangle())
            }
            .buttonStyle(AppPressableButtonStyle())
            .accessibilityLabel("搜索作者 \(query)")
            .accessibilityIdentifier("detail.author.searchButton")
        } else {
            Text(displayText)
                .appFont(size: fontSize, weight: weight)
                .foregroundStyle(color)
                .lineLimit(1)
        }
    }

    private func presentAuthLoginForDetail(reason: String) {
        cancelInlineEditing()
        SourceAuthRecoveryLauncher.requestLoginAndResume(
            sourceID: viewModel.currentSourceID,
            reason: reason,
            kind: .reloadBookDetail,
            bookID: viewModel.bookID,
            dependencies: container.sourceAuthRecoveryDependencies,
            onUnavailable: { showTip($0) },
            resume: { await viewModel.reloadAfterAuthentication() }
        )
    }
}

private extension View {
    @ViewBuilder
    func bookDetailBottomActionBar<Bar: View>(@ViewBuilder _ bar: @escaping () -> Bar) -> some View {
        if #available(iOS 15.2, *) {
            safeAreaInset(edge: .bottom, content: bar)
        } else {
            // 早期 iOS 15 保留独立的底栏，按按钮换行后的实际高度留位。
            VStack(spacing: 0) {
                self.frame(maxHeight: .infinity)
                bar()
            }
        }
    }
}

private struct DetailCoverMenu: ViewModifier {
    let canRestoreOriginal: Bool
    @Binding var notice: String?
    let onApplyCover: @MainActor (Data?) async throws -> Void
    @State private var pickingPhoto = false
    @State private var importingFile = false
    @State private var busy = false

    func body(content: Content) -> some View {
        content
            .contextMenu {
                Button { pickingPhoto = true } label: {
                    Label("从照片选择", systemImage: "photo")
                }
                Button { importingFile = true } label: {
                    Label("从文件选择", systemImage: "folder")
                }
                Button { save(nil) } label: {
                    Label("恢复原封面", systemImage: "arrow.uturn.backward")
                }
                .disabled(!canRestoreOriginal)
            }
            .disabled(busy)
            .modifier(BookCoverImporters(pickingPhoto: $pickingPhoto, importingFile: $importingFile,
                                         busy: $busy) { result in
                switch result {
                case .success(let data): save(data)
                case .failure(let error): notice = error.localizedDescription
                }
            })
    }

    private func save(_ data: Data?) {
        guard !busy else { return }
        busy = true
        Task { @MainActor in
            defer { busy = false }
            do {
                try await onApplyCover(data)
            } catch {
                notice = error.localizedDescription
            }
        }
    }
}

/// 详情页书名：纸墨系统衬线，灯下系统字体。
private struct DetailTitleFont: ViewModifier {
    let dengxia: Bool
    func body(content: Content) -> some View {
        if dengxia { content.dengxiaTitle(size: 25, bold: true) }
        else { content.font(.system(size: 28, weight: .bold, design: .serif)) }
    }
}

private struct DetailSectionTitleFont: ViewModifier {
    let dengxia: Bool
    func body(content: Content) -> some View {
        if dengxia { content.dengxiaTitle(size: 17, bold: true) }
        else { content.appFont(size: 18, weight: .bold) }
    }
}

private struct DetailIntroFont: ViewModifier {
    let dengxia: Bool
    func body(content: Content) -> some View {
        if dengxia { content.dengxiaTitle(size: 15.5) }
        else { content.appFont(size: 15.5) }
    }
}

/// 纸墨：圆角卡片；灯下：山水底上的半透明白卡。
struct DetailSurface: ViewModifier {
    let dengxia: Bool
    let padded: Bool
    func body(content: Content) -> some View {
        if dengxia {
            content
                .padding(.horizontal, 18)
                .padding(.vertical, padded ? 16 : 0)
                .modifier(DengxiaGlassCard())
        } else {
            content
                .padding(padded ? 18 : 0)
                .background(RoundedRectangle(cornerRadius: 22, style: .continuous).fill(InkPaper.surface.opacity(0.92)))
                .overlay(RoundedRectangle(cornerRadius: 22, style: .continuous).strokeBorder(InkPaper.hairline, lineWidth: 0.6))
        }
    }
}

/// 详情页直接保存，编辑器先预览，两处共用图片选择和文件读取逻辑。
struct BookCoverImporters: ViewModifier {
    @Binding var pickingPhoto: Bool
    @Binding var importingFile: Bool
    @Binding var busy: Bool
    let acceptImage: @MainActor (Result<Data, Error>) -> Void

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $pickingPhoto) {
                BookCoverPhotoPicker { result in
                    pickingPhoto = false
                    if let result { acceptImage(result) }
                }
            }
            .fileImporter(isPresented: $importingFile, allowedContentTypes: [.image]) { result in
                busy = true
                Task { @MainActor in
                    let image = await Task.detached(priority: .utility) {
                        result.flatMap { url in Result { try BookCoverPhotoPicker.read(url) } }
                    }.value
                    busy = false
                    acceptImage(image)
                }
            }
    }
}

private struct BookCoverPhotoPicker: UIViewControllerRepresentable {
    let onSelection: @MainActor (Result<Data, Error>?) -> Void

    nonisolated static func read(_ url: URL) throws -> Data {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 20 * 1024 * 1024 else { throw LocalBookImportError.invalid(String(localized: "请选择 20 MB 以内的封面图片。")) }
        return try Data(contentsOf: url)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration()
        config.filter = .images
        config.selectionLimit = 1
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }
    func updateUIViewController(_ controller: PHPickerViewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(onSelection) }
    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onSelection: @MainActor (Result<Data, Error>?) -> Void
        init(_ onSelection: @escaping @MainActor (Result<Data, Error>?) -> Void) { self.onSelection = onSelection }
        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            guard let provider = results.first?.itemProvider else {
                Task { @MainActor in onSelection(nil) }; return
            }
            provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { url, error in
                let result = Result<Data, Error> {
                    if let error { throw error }
                    guard let url else { throw LocalBookImportError.invalid(String(localized: "无法读取封面图片。")) }
                    return try BookCoverPhotoPicker.read(url)
                }
                Task { @MainActor in self.onSelection(result) }
            }
        }
    }
}
