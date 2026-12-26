import SwiftUI
import ImageIO
import UIKit

/// 纯图片 EPUB（漫画）的识别与页面列表。只读本书目录内的章节文件，不解码图片。
enum LocalComicPages {
    struct Page: Identifiable, Hashable {
        let id: Int
        let chapterIndex: Int
        let url: URL
        var aspectRatio: CGFloat = 0.7
    }

    /// 旧判定只看卷首，插图较多的小说会被误认成漫画。
    private static let cacheKey = "local_comic_detection_v3"

    /// EPUB 导入时资源解压在 `<id>/contents`，章节路径相对它（`LocalBookLibrary`、`LocalBookPublicationReader` 同此）。
    static func contentRoot(_ book: LocalBook) -> URL {
        LocalBookFiles.directory(book.id).appendingPathComponent("contents", isDirectory: true)
    }

    /// 抽样检查章节：绝大多数章节几乎没有文字、只有图片时按漫画打开。结果按书缓存。
    static func isComic(_ book: LocalBook, root: URL? = nil) -> Bool {
        guard book.format == .epub, !book.chapters.isEmpty else { return false }
        var cache = UserDefaults.standard.dictionary(forKey: cacheKey) as? [String: Bool] ?? [:]
        if let cached = cache[book.id] { return cached }
        let root = root ?? contentRoot(book)
        let sampleCount = min(12, book.chapters.count)
        let divider = max(1, sampleCount - 1)
        let sample = (0..<sampleCount).map { (book.chapters.count - 1) * $0 / divider }
        var imageOnly = 0
        var checked = 0
        for index in sample {
            guard let (text, images) = scan(book.chapters[index].path, root: root) else { continue }
            checked += 1
            if !images.isEmpty, text.count <= 30 { imageOnly += 1 }
        }
        let result = checked > 0 && Double(imageOnly) / Double(checked) >= 0.8
        cache[book.id] = result
        UserDefaults.standard.set(cache, forKey: cacheKey)
        return result
    }

    /// 进度与正文阅读器同一含义：chapterIndex + 该章内的进度（0...1）。
    /// 这样升级前用正文阅读器读到一半的漫画 EPUB，换到漫画阅读器后仍从原章节继续。
    static func restoredPage(in pages: [Page], chapter: Int, progression: Double) -> Int {
        let inChapter = pages.filter { $0.chapterIndex == chapter }
        guard let first = inChapter.first else {
            // 保存的章节没有图片：落到它之后的第一页。
            return pages.first(where: { $0.chapterIndex > chapter })?.id ?? 0
        }
        let ratio = progression.isFinite ? min(max(progression, 0), 1) : 0
        return first.id + Int((ratio * Double(inChapter.count - 1)).rounded())
    }

    static func savedPosition(in pages: [Page], page index: Int) -> (chapter: Int, progression: Double) {
        guard !pages.isEmpty else { return (0, 0) }
        let page = pages[min(max(index, 0), pages.count - 1)]
        let inChapter = pages.filter { $0.chapterIndex == page.chapterIndex }
        let within = page.id - (inChapter.first?.id ?? page.id)
        let progression = inChapter.count > 1 ? Double(within) / Double(inChapter.count - 1) : 0
        return (page.chapterIndex, progression)
    }

    static func pages(_ book: LocalBook, root: URL? = nil) -> [Page] {
        let root = root ?? contentRoot(book)
        var result: [Page] = []
        for (index, chapter) in book.chapters.enumerated() {
            guard let (_, images) = scan(chapter.path, root: root) else { continue }
            for url in images {
                result.append(Page(id: result.count, chapterIndex: index, url: url, aspectRatio: imageAspectRatio(url)))
            }
        }
        return result
    }

    /// Image metadata is read along with the page list off the main actor. Reserve the final
    /// height before decoding, so images loading above the viewport cannot move the reading line.
    static func imageAspectRatio(_ url: URL) -> CGFloat {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? NSNumber,
              let height = properties[kCGImagePropertyPixelHeight] as? NSNumber,
              width.doubleValue > 0, height.doubleValue > 0 else { return 0.7 }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.intValue ?? 1
        let ratio = CGFloat(width.doubleValue / height.doubleValue)
        return (5...8).contains(orientation) ? 1 / ratio : ratio
    }

    /// Ignore prefetched cells outside the viewport; choose the page at the reading line.
    static func visiblePage(frames: [Int: CGRect], viewportHeight: CGFloat) -> Int? {
        guard viewportHeight > 0 else { return nil }
        let visible = frames.filter { $0.value.maxY > 0 && $0.value.minY < viewportHeight }
            .sorted { $0.value.minY == $1.value.minY ? $0.key < $1.key : $0.value.minY < $1.value.minY }
        let line = min(40, viewportHeight * 0.1)
        return visible.first(where: { $0.value.minY <= line && $0.value.maxY > line })?.key ?? visible.first?.key
    }

    /// 返回章节的纯文字和其中图片（<img src> 与 SVG 包装里的 <image href>）的本地地址。
    static func scan(_ path: String, root: URL) -> (String, [URL])? {
        let pathWithoutFragment = path.components(separatedBy: "#").first ?? path
        guard let fileURL = try? LocalBookFiles.resource(pathWithoutFragment, in: root),
              let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path))?[.size] as? NSNumber,
              size.intValue <= 4 * 1024 * 1024,
              let html = try? String(contentsOf: fileURL, encoding: .utf8) else { return nil }
        let ns = html as NSString
        let pattern = #"<(?:img|image)\b[^>]*?\s(?:src|xlink:href|href)\s*=\s*["']([^"']+)["']"#
        let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        var images: [URL] = []
        let base = fileURL.deletingLastPathComponent()
        let rootPath = root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
        for match in regex?.matches(in: html, range: NSRange(location: 0, length: ns.length)) ?? [] {
            let raw = ns.substring(with: match.range(at: 1)).removingPercentEncoding ?? ns.substring(with: match.range(at: 1))
            guard !raw.lowercased().hasPrefix("http"), !raw.lowercased().hasPrefix("data:") else { continue }
            let resolved = base.appendingPathComponent(raw).standardizedFileURL.resolvingSymlinksInPath()
            guard resolved.path.hasPrefix(rootPath), FileManager.default.fileExists(atPath: resolved.path) else { continue }
            images.append(resolved)
        }
        var body = html
        if let start = html.range(of: "<body", options: .caseInsensitive) { body = String(html[start.lowerBound...]) }
        let text = body
            .replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
            .replacingOccurrences(of: "&nbsp;", with: "")
            .filter { !$0.isWhitespace }
        return (text, images)
    }
}

/// 本地漫画阅读：竖向连续滚动；接入统一阅读器外壳（ReaderTopBar / ReaderBottomControls /
/// ReaderPanelShell / ReaderChromePolicy），底部面板提供章节目录与阅读设置，底部控件随菜单沉浸收起。
struct LocalComicReaderView: View {
    let book: LocalBook
    @ObservedObject var library: LocalBookLibrary
    var initialChapter: Int? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.bookCloseAction) private var bookCloseAction
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var inheritedColorScheme
    @Environment(\.readerSystemColorScheme) private var readerSystemColorScheme
    @Environment(\.appRootColorScheme) private var appRootColorScheme

    @State private var pages: [LocalComicPages.Page] = []
    @State private var isLoading = true
    @State private var chromeVisible = true
    @State private var currentPage = 0
    @State private var restored = false
    @State private var pendingRestorePage: Int?
    @State private var restoreAdjustment: CGFloat?
    /// 目录 / 进度条跳转目标页；滚动视图内用 ScrollViewReader 消费后清空。
    @State private var programmaticJumpPage: Int?
    @State private var readingPosition = LocalComicReadingPosition()
    @State private var actualReadingGate = ActualReadingSessionGate()
    @State private var awaitsInitialTargetConfirmation: Bool
    @State private var displayedPageIDs: Set<Int> = []
    @State private var readingSession = ReadingSessionCoordinator(mediaType: .comic)

    init(book: LocalBook, library: LocalBookLibrary, initialChapter: Int? = nil) {
        self.book = book
        self.library = library
        self.initialChapter = initialChapter
        _awaitsInitialTargetConfirmation = State(initialValue: initialChapter != nil)
    }
    @State private var isReaderVisible = false
    @State private var viewportSafeAreaInsets = EdgeInsets()
    @StateObject private var readerPreferences = ReaderPreferencesStore()
    @AppStorage(ReaderTimedKeepScreenOn.storageKey) private var keepScreenOnMinutes = 0
    @State private var panelState = ReaderPanelTransitionState<LocalComicPanel>()
    @State private var panelNavigation = ReaderPanelNavigation<LocalComicPanel>()

    /// 本地漫画底部面板：章节目录、阅读设置（常亮）。
    private enum LocalComicPanel: String, Identifiable, Equatable {
        case catalog
        case settings

        var id: String { rawValue }

        var title: String {
            switch self {
            case .catalog: return "目录"
            case .settings: return "阅读设置"
            }
        }
    }

    /// 有图片的章节分组（按页序中的 chapterIndex 连续分组）。
    private struct ChapterGroup: Identifiable, Equatable {
        let index: Int
        let title: String
        let firstPage: Int
        let pageCount: Int

        var id: Int { index }
    }

    private var activePanel: LocalComicPanel? { panelState.active }
    private var renderedPanel: LocalComicPanel? { panelState.rendered }
    private var isRenderedPanelVisible: Bool { panelState.isVisible }
    private var readerChromeAnimation: Animation { ReaderChromePolicy.animation(reduceMotion: reduceMotion) }
    private var capabilities: ReaderCapabilities { .localComic }

    /// 经典皮肤下保持深色 chrome；其余主题随 App 外观，App 跟随系统时按真实设备明暗切换。
    private var panelColorScheme: ColorScheme {
        if AppSkinBehavior.active.comicForcesDarkScheme { return .dark }
        return appRootColorScheme ?? readerSystemColorScheme ?? inheritedColorScheme
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            contentLayer
            chromeBars
                .zIndex(20)
            let showsPanelBackdrop = renderedPanel != nil
            Group {
                if showsPanelBackdrop {
                    ReaderDimmedBackdrop(
                        isVisible: isRenderedPanelVisible,
                        opacity: 0.25,
                        onTap: closeActivePanel
                    )
                }
            }
            .animation(readerChromeAnimation, value: showsPanelBackdrop && isRenderedPanelVisible)
            .zIndex(7)
            if let renderedPanel {
                panelShell(for: renderedPanel)
                    .environment(\.colorScheme, panelColorScheme)
                    .zIndex(8)
            }
        }
        .modifier(ReaderSafeAreaObserver(insets: $viewportSafeAreaInsets, hasMeasured: .constant(true)))
        .readerSystemStatusBar(
            followsSystemAppearance: appRootColorScheme == nil,
            menuVisible: chromeVisible || activePanel != nil,
            backgroundColor: .black,
            resolvedColorScheme: panelColorScheme
        )
        .environment(\.colorScheme, panelColorScheme)
        .readerPersistentOverlaysHidden(readerPreferences.autoHideHomeIndicator && !chromeVisible && activePanel == nil)
        .readerKeepScreenOn(readerPreferences.keepScreenOn, minutes: keepScreenOnMinutes)
        .onAppear {
            isReaderVisible = true
            actualReadingGate.reset(active: true)
            LocalReaderPresentationState.shared.begin()
            syncReadingSession()
        }
        .onChangeCompat(of: scenePhase) { newPhase in
            syncReadingSession(phase: newPhase)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            readingSession.pause()
        }
        .onChangeCompat(of: book.id) { _ in
            actualReadingGate.reset(active: true)
            awaitsInitialTargetConfirmation = false
            displayedPageIDs.removeAll()
            syncReadingSession()
        }
        .task {
            let book = self.book
            let loaded = await Task.detached(priority: .userInitiated) { LocalComicPages.pages(book) }.value
            guard !Task.isCancelled else { return }
            pages = loaded
            isLoading = false
            syncReadingSession()
            // 首次打开先给 1.5 秒看清返回入口，再自动隐藏。
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard !Task.isCancelled, activePanel == nil, renderedPanel == nil else { return }
            withAnimation(readerChromeAnimation) { chromeVisible = false }
        }
        .onDisappear {
            isReaderVisible = false
            let updateSource = actualReadingGate.invalidateCapturingProgressSaveSource()
            LocalReaderPresentationState.shared.end()
            readingSession.end()
            save(readingUpdateSource: updateSource)
        }
    }

    // MARK: - 内容

    @ViewBuilder
    private var contentLayer: some View {
        if isLoading {
            ProgressView("正在打开漫画…").tint(.white).foregroundStyle(.white)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if pages.isEmpty {
            VStack(spacing: AppSpacing.compact) {
                Text("这本 EPUB 里没有找到图片。").foregroundStyle(.white)
                Button("返回书架", action: finish).buttonStyle(.borderedProminent)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            GeometryReader { viewport in
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(spacing: 0) {
                            ForEach(pages) { page in
                                LocalComicPageView(url: page.url, aspectRatio: page.aspectRatio) {
                                    displayedPageIDs.insert(page.id)
                                    confirmActualComicReadingIfCurrentDisplayed()
                                }
                                    .id(page.id)
                                    .background(GeometryReader { geometry in
                                        Color.clear.preference(key: LocalComicPageFrames.self,
                                            value: [page.id: geometry.frame(in: .named("localComicViewport"))])
                                    })
                            }
                        }
                        .background(LocalComicOffsetRestorer(adjustment: restoreAdjustment) {
                            pendingRestorePage = nil
                            restoreAdjustment = nil
                            confirmActualComicReadingIfCurrentDisplayed()
                        })
                    }
                    .coordinateSpace(name: "localComicViewport")
                    .ignoresSafeArea(edges: .bottom)
                    .onPreferenceChange(LocalComicPageFrames.self) { frames in
                        readingPosition.frames = frames
                        readingPosition.viewportHeight = viewport.size.height
                        updateVisiblePosition(frames, viewportHeight: viewport.size.height)
                    }
                    .onChangeCompat(of: restored) { ready in
                        if ready {
                            updateVisiblePosition(readingPosition.frames, viewportHeight: readingPosition.viewportHeight)
                            confirmActualComicReadingIfCurrentDisplayed()
                        }
                    }
                    .onChangeCompat(of: pendingRestorePage) { _ in
                        confirmActualComicReadingIfCurrentDisplayed()
                    }
                    .onChangeCompat(of: currentPage) { _ in
                        confirmActualComicReadingIfCurrentDisplayed()
                    }
                    .onChangeCompat(of: programmaticJumpPage) { target in
                        guard let target, pages.indices.contains(target) else { return }
                        programmaticJumpPage = nil
                        pendingRestorePage = nil
                        restoreAdjustment = nil
                        proxy.scrollTo(target, anchor: .top)
                        currentPage = target
                    }
                    .simultaneousGesture(DragGesture().onChanged { _ in
                        pendingRestorePage = nil
                        restoreAdjustment = nil
                        // 菜单显示时滑动：先收起菜单，滚动照常进行。
                        if chromeVisible, activePanel == nil, renderedPanel == nil { hideChrome() }
                    })
                    .task {
                        guard !restored else { return }
                        let target = LocalComicPages.restoredPage(in: pages, chapter: initialChapter ?? book.chapterIndex,
                                                                  progression: initialChapter == nil ? book.progression : 0)
                        currentPage = target
                        readingPosition.fraction = initialChapter == nil ? (book.comicPageOffset ?? 0) : 0
                        pendingRestorePage = target
                        guard !Task.isCancelled else { return }
                        if target > 0 { proxy.scrollTo(target, anchor: .top) }
                        restored = true
                    }
                }
            }
            .contentShape(Rectangle())
            .onTapGesture { toggleChrome() }
        }
    }

    private func updateVisiblePosition(_ frames: [Int: CGRect], viewportHeight: CGFloat) {
        guard restored else { return }
        if let target = pendingRestorePage {
            guard let frame = frames[target], frame.maxY > 0,
                  frame.minY < viewportHeight else { return }
            let fraction = readingPosition.fraction.isFinite ? min(max(readingPosition.fraction, 0), 1) : 0
            if fraction > 0 {
                if restoreAdjustment == nil { restoreAdjustment = frame.minY + CGFloat(fraction) * frame.height }
                return
            }
            pendingRestorePage = nil
        }
        if let visible = LocalComicPages.visiblePage(frames: frames, viewportHeight: viewportHeight),
           let frame = frames[visible] {
            if visible != currentPage { currentPage = visible }
            let fraction = frame.height > 0 ? Double(min(max(-frame.minY / frame.height, 0), 1)) : 0
            readingPosition.fraction = fraction
        }
    }

    // MARK: - 统一壳子：顶栏 / 底栏 / 面板

    private var chromeBars: some View {
        let layout = ReaderBottomBarLayout()
        let topHeight = viewportSafeAreaInsets.top + ReadingChromeStyle.topBarHeight
        let bottomHeight = viewportSafeAreaInsets.bottom + layout.height
        return ZStack {
            topOverlay
                .readerChromeBarVisibility(chromeVisible, hiddenOffset: -topHeight, reduceMotion: reduceMotion, animation: readerChromeAnimation)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            bottomOverlay
                .readerChromeBarVisibility(chromeVisible, hiddenOffset: bottomHeight, reduceMotion: reduceMotion, animation: readerChromeAnimation)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .ignoresSafeArea()
    }

    private var pageCounterText: String {
        pages.isEmpty ? "" : "\(min(currentPage + 1, pages.count))/\(pages.count)"
    }

    private var pageCounterAccessory: AnyView? {
        guard !pages.isEmpty else { return nil }
        let isInk = AppSkinLayout.active.readerBars.isInk
        return AnyView(
            Text(pageCounterText)
                .appChromeFont(size: 13, weight: .medium)
                .monospacedDigit()
                .foregroundStyle(isInk ? InkReader.secondary : ReadingChromeStyle.iconTint)
                .padding(.horizontal, 6)
                .accessibilityIdentifier("localComic.pageCounter")
        )
    }

    @ViewBuilder
    private var topOverlay: some View {
        let isInk = AppSkinLayout.active.readerBars.isInk
        let bar = ReaderTopBar(
            style: isInk ? .ink : .classic,
            bookTitle: book.title,
            isBookmarked: false,
            showsBookmark: false,
            chapterAccessibilityValue: pageCounterText,
            horizontalInsets: viewportSafeAreaInsets,
            titleAccessibilityIdentifier: "localComic.title",
            backAccessibilityIdentifier: "localComic.back",
            moreAccessibilityIdentifier: "localComic.more",
            trailingAccessory: pageCounterAccessory,
            onBack: finish,
            onBookmark: {},
            onMore: { openPanel(.settings) }
        )
        .padding(.top, viewportSafeAreaInsets.top)
        .frame(height: viewportSafeAreaInsets.top + ReadingChromeStyle.topBarHeight, alignment: .bottom)
        .readerHeaderPullDown(isEnabled: chromeVisible && activePanel == nil) {
            finish()
        }
        if isInk {
            bar
                .background(InkChrome.paperBar.ignoresSafeArea(edges: .top))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(InkReader.hairline).frame(height: 0.5)
                }
        } else {
            bar
                .background(ReadingChromeStyle.background.ignoresSafeArea(edges: .top))
                .overlay(alignment: .bottom) {
                    Rectangle().fill(Color.black.opacity(0.55)).frame(height: 1)
                }
        }
    }

    private var bottomOverlay: some View {
        let layout = ReaderBottomBarLayout()
        return ReaderBottomControls(
            layout: layout,
            stepper: readerChapterStepper,
            items: bottomBarItems,
            animation: readerChromeAnimation,
            showsProgress: !panelState.retractsProgressRow
        )
        .padding(.leading, viewportSafeAreaInsets.leading)
        .padding(.trailing, viewportSafeAreaInsets.trailing)
        .padding(.bottom, viewportSafeAreaInsets.bottom)
        .readerBottomBarBackground(layout, safeBottomInset: viewportSafeAreaInsets.bottom)
    }

    private var bottomBarItems: [ReaderBottomBar.Item] {
        ReaderBottomBar.makeItems(
            capabilities: capabilities,
            accessibilityIDPrefix: "localComic.tab",
            isSelected: { id in
                switch id {
                case "catalog": return activePanel == .catalog
                case "settings": return activePanel == .settings
                default: return false
                }
            },
            action: { id in
                switch id {
                case "catalog": togglePanel(.catalog)
                case "settings": togglePanel(.settings)
                default: break
                }
            }
        )
    }

    private var chapterGroups: [ChapterGroup] {
        var groups: [ChapterGroup] = []
        for (offset, page) in pages.enumerated() {
            if let last = groups.last, last.index == page.chapterIndex {
                groups[groups.count - 1] = ChapterGroup(
                    index: last.index,
                    title: last.title,
                    firstPage: last.firstPage,
                    pageCount: last.pageCount + 1
                )
            } else {
                let title = book.chapters.indices.contains(page.chapterIndex)
                    ? book.chapters[page.chapterIndex].title
                    : "第 \(page.chapterIndex + 1) 章"
                groups.append(ChapterGroup(index: page.chapterIndex, title: title, firstPage: offset, pageCount: 1))
            }
        }
        return groups
    }

    private var currentChapterIndex: Int {
        guard pages.indices.contains(currentPage) else { return pages.first?.chapterIndex ?? 0 }
        return pages[currentPage].chapterIndex
    }

    private var readerChapterStepper: ReaderBottomChapterStepper {
        let total = pages.count
        let groups = chapterGroups
        let currentGroupIndex = groups.firstIndex { $0.index == currentChapterIndex } ?? 0
        return ReaderBottomChapterStepper(
            canGoPrevious: currentGroupIndex > 0,
            canGoNext: currentGroupIndex + 1 < groups.count,
            progress: ReaderPaginationController.progress(currentPage: currentPage, totalPages: total),
            currentPage: currentPage,
            totalPages: total,
            onPrevious: {
                guard currentGroupIndex > 0 else { return }
                jump(toPage: groups[currentGroupIndex - 1].firstPage)
            },
            onNext: {
                guard currentGroupIndex + 1 < groups.count else { return }
                jump(toPage: groups[currentGroupIndex + 1].firstPage)
            },
            onScrub: { value in
                guard let page = ReaderPaginationController.pageIndex(forProgress: value, totalPages: total) else { return }
                jump(toPage: page)
            }
        )
    }

    private func jump(toPage page: Int) {
        guard pages.indices.contains(page) else { return }
        programmaticJumpPage = page
        currentPage = page
    }

    private func panelShell(for panel: LocalComicPanel) -> some View {
        let layout = ReaderBottomBarLayout()
        return ReaderPanelShell(
            title: panel.title,
            onClose: { closeActivePanel() },
            idealContentHeight: panel == .catalog ? 420 : 56,
            fitsContentHeight: panel == .settings,
            isVisible: isRenderedPanelVisible,
            reduceMotion: reduceMotion,
            horizontalInsets: viewportSafeAreaInsets,
            safeBottomInset: viewportSafeAreaInsets.bottom,
            toolbarHeight: layout.panelAnchorHeight,
            bottomOffset: layout.panelAnchorHeight + viewportSafeAreaInsets.bottom,
            cardAccessibilityIdentifier: "localComic.panel.\(panel.rawValue)",
            contentAccessibilityIdentifier: "localComic.panel.content"
        ) {
            panelContent(panel)
                .id(panel.id)
                .transition(.opacity)
        }
    }

    @ViewBuilder
    private func panelContent(_ panel: LocalComicPanel) -> some View {
        switch panel {
        case .catalog:
            catalogPanelContent
        case .settings:
            VStack(spacing: 0) {
                ReaderToolbarTextButton(title: "常亮", isSelected: readerPreferences.keepScreenOn) {
                    readerPreferences.keepScreenOn.toggle()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
            }
            .frame(maxWidth: .infinity)
            .background(ReaderSettingsStyle.panelBackground)
        }
    }

    private var catalogPanelContent: some View {
        let groups = chapterGroups
        let activeChapter = currentChapterIndex
        return VStack(spacing: 0) {
            ForEach(groups) { group in
                Button {
                    jump(toPage: group.firstPage)
                    closeActivePanel()
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "bookmark")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(group.index == activeChapter ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.56))
                            .frame(width: 22)
                        Text(group.title)
                            .appChromeFont(size: 15, weight: group.index == activeChapter ? .semibold : .regular)
                            .foregroundStyle(group.index == activeChapter ? ReaderSettingsStyle.accent : ReadingChromeStyle.onChrome(0.9))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text("\(group.pageCount) 页")
                            .appChromeFont(size: 12)
                            .foregroundStyle(ReadingChromeStyle.onChrome(0.56))
                    }
                    .padding(.horizontal, AppSpacing.large)
                    .padding(.vertical, 13)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("localComic.catalog.chapter.\(group.index)")
                if group.index != groups.last?.index {
                    ReaderSettingsDivider()
                }
            }
        }
        .frame(maxWidth: .infinity)
        .background(ReaderSettingsStyle.panelBackground)
    }

    private func openPanel(_ panel: LocalComicPanel) {
        let animation = panelState.openingAnimation(reduceMotion: reduceMotion, isFullScreen: false)
        withAnimation(animation) {
            panelState.applyOpen(panel)
        }
    }

    private func togglePanel(_ panel: LocalComicPanel) {
        if activePanel == panel {
            closeActivePanel()
        } else {
            openPanel(panel)
        }
    }

    private func closeActivePanel() {
        let animation = panelState.closingAnimation(reduceMotion: reduceMotion, isFullScreen: false)
        var transition = 0
        withAnimation(animation) {
            transition = panelState.applyClose()
        }
        ReaderPanelTransitionState.scheduleRetirement(
            token: transition,
            reduceMotion: reduceMotion,
            isFullScreen: false,
            state: $panelState,
            navigation: $panelNavigation
        )
    }

    private func toggleChrome() {
        guard activePanel == nil, renderedPanel == nil else { return }
        AppHaptics.light()
        withAnimation(readerChromeAnimation) { chromeVisible.toggle() }
    }

    private func hideChrome() {
        guard activePanel == nil, renderedPanel == nil else { return }
        withAnimation(readerChromeAnimation) { chromeVisible = false }
    }

    private func finish() {
        isReaderVisible = false
        let updateSource = actualReadingGate.invalidateCapturingProgressSaveSource()
        readingSession.end()
        save(readingUpdateSource: updateSource)
        // 从书架翻书进来的先合上封面再收起。
        if bookCloseAction?() == true { return }
        dismiss()
    }

    private func syncReadingSession(phase: ScenePhase? = nil) {
        let effectivePhase = phase ?? scenePhase
        if !isLoading && pages.isEmpty {
            readingSession.end()
            return
        }
        let canTrack = ReadingSessionPolicy.canTrack(
            isSceneActive: effectivePhase == .active,
            isViewVisible: isReaderVisible,
            hasReadableContent: !isLoading && !pages.isEmpty
        )
        readingSession.sync(
            bookID: LocalBookReadAloudSource.bookID(for: book),
            bookTitle: book.title,
            canTrack: canTrack
        )
    }

    private func confirmActualComicReadingIfCurrentDisplayed() {
        guard isReaderVisible,
              restored,
              pendingRestorePage == nil,
              displayedPageIDs.contains(currentPage) else {
            return
        }
        awaitsInitialTargetConfirmation = false
        guard let confirmedAt = actualReadingGate.confirmActualReading(eventTime: Date()) else {
            return
        }
        LastActualReadingStore.shared.record(
            bookID: book.id,
            sourceID: "",
            mediaKind: "comic",
            isLocal: true,
            lastReadAt: confirmedAt,
            source: .actualReading
        )
    }

    private func save(readingUpdateSource: LastActualReadingUpdateSource? = nil) {
        guard !pages.isEmpty, restored, pendingRestorePage == nil, !awaitsInitialTargetConfirmation else { return }
        let (chapter, progression) = LocalComicPages.savedPosition(in: pages, page: currentPage)
        let id = book.id
        let offset = readingPosition.fraction
        let eventTime = Date()
        let updateSource = readingUpdateSource ?? actualReadingGate.progressSaveUpdateSource
        Task {
            await library.saveProgress(
                id: id,
                chapter: chapter,
                progression: progression,
                comicPageOffset: offset,
                refreshShelf: true,
                eventTime: eventTime,
                readingUpdateSource: updateSource
            )
        }
    }
}

/// 单页：后台降采样解码，按图片比例占满屏宽。
private struct LocalComicPageView: View {
    let url: URL
    let aspectRatio: CGFloat
    let onImageDisplayed: () -> Void
    @State private var image: UIImage?

    var body: some View {
        Color.black
            .aspectRatio(aspectRatio, contentMode: .fit)
            .overlay {
                if let image {
                    Image(uiImage: image).resizable().scaledToFit()
                } else {
                    ProgressView().tint(.white)
                }
            }
        .task(id: url) {
            let url = self.url
            let decoded = await Task.detached(priority: .userInitiated) { Self.decode(url) }.value
            guard !Task.isCancelled else { return }
            image = decoded
            if decoded != nil {
                onImageDisplayed()
            }
        }
        .accessibilityLabel("漫画页")
    }

    private nonisolated static func decode(_ url: URL) -> UIImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let cg = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: 2000,
                kCGImageSourceCreateThumbnailWithTransform: true
              ] as CFDictionary) else { return nil }
        return UIImage(cgImage: cg)
    }
}

private struct LocalComicPageFrames: PreferenceKey {
    static let defaultValue: [Int: CGRect] = [:]
    static func reduce(value: inout [Int: CGRect], nextValue: () -> [Int: CGRect]) {
        value.merge(nextValue(), uniquingKeysWith: { _, new in new })
    }
}

/// iOS 15-compatible one-shot correction after ScrollViewReader has materialized the saved page.
/// Like BookshelfVerticalBounceProbe, only touches this view's enclosing scroll view.
private struct LocalComicOffsetRestorer: UIViewRepresentable {
    let adjustment: CGFloat?
    let completion: () -> Void
    func makeUIView(context: Context) -> Probe { Probe() }
    func updateUIView(_ view: Probe, context: Context) {
        view.adjustment = adjustment
        view.completion = completion
        view.applyWhenAttached()
    }
    final class Probe: UIView {
        var adjustment: CGFloat?
        var completion: (() -> Void)?
        private var applied = false
        private var displayLink: CADisplayLink?
        private weak var scrollView: UIScrollView?
        private var targetY: CGFloat = 0
        private var stableFrames = 0
        private var remainingFrames = 60

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { stop() } else { applyWhenAttached() }
        }

        private func stop() { displayLink?.invalidate(); displayLink = nil }
        private func finish() {
            applied = true
            stop()
            completion?()
        }

        func applyWhenAttached() {
            if adjustment == nil { stop(); return }
            DispatchQueue.main.async { [weak self] in
                guard let self, !self.applied, self.displayLink == nil,
                      let delta = self.adjustment, self.window != nil else { return }
                var candidate = self.superview
                while let view = candidate {
                    if let scroll = view as? UIScrollView {
                        guard !scroll.isDragging, !scroll.isTracking, !scroll.isDecelerating else { self.finish(); return }
                        self.scrollView = scroll
                        self.targetY = scroll.contentOffset.y + delta
                        self.stableFrames = 0
                        self.remainingFrames = 60
                        let link = CADisplayLink(target: self, selector: #selector(self.settlePosition))
                        self.displayLink = link
                        link.add(to: .main, forMode: .common)
                        return
                    }
                    candidate = view.superview
                }
            }
        }

        @objc private func settlePosition() {
            guard let scroll = scrollView, window != nil, adjustment != nil else { stop(); return }
            guard !scroll.isDragging, !scroll.isTracking, !scroll.isDecelerating else { finish(); return }
            // ScrollViewReader may finish its page-top layout on a later frame. Keep the
            // final position until layout settles, then release control before user scrolling.
            let minimum = -scroll.adjustedContentInset.top
            let maximum = max(minimum, scroll.contentSize.height - scroll.bounds.height + scroll.adjustedContentInset.bottom)
            let target = min(max(targetY, minimum), maximum)
            if abs(scroll.contentOffset.y - target) < 0.5 {
                stableFrames += 1
            } else {
                stableFrames = 0
                scroll.setContentOffset(CGPoint(x: scroll.contentOffset.x, y: target), animated: false)
            }
            remainingFrames -= 1
            if stableFrames >= 3 || remainingFrames == 0 {
                finish()
            }
        }
    }
}

/// The fraction is persistence-only: updating it while dragging must not invalidate SwiftUI body.
private final class LocalComicReadingPosition {
    var fraction: Double = 0
    var frames: [Int: CGRect] = [:]
    var viewportHeight: CGFloat = 0
}
