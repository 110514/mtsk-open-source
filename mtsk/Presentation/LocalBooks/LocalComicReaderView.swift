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

/// 本地漫画阅读：竖向连续滚动；轻点任意位置显示 / 隐藏顶部栏（返回书架、书名、页码）。
struct LocalComicReaderView: View {
    let book: LocalBook
    @ObservedObject var library: LocalBookLibrary
    var initialChapter: Int? = nil
    @Environment(\.dismiss) private var dismiss
    @Environment(\.bookCloseAction) private var bookCloseAction
    @Environment(\.scenePhase) private var scenePhase

    @State private var pages: [LocalComicPages.Page] = []
    @State private var isLoading = true
    @State private var chromeVisible = true
    @State private var currentPage = 0
    @State private var restored = false
    @State private var pendingRestorePage: Int?
    @State private var restoreAdjustment: CGFloat?
    @State private var readingPosition = LocalComicReadingPosition()
    @State private var readingSession = ReadingSessionCoordinator(mediaType: .comic)
    @State private var isReaderVisible = false

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.ignoresSafeArea()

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
                                    LocalComicPageView(url: page.url, aspectRatio: page.aspectRatio)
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
                            if ready { updateVisiblePosition(readingPosition.frames, viewportHeight: readingPosition.viewportHeight) }
                        }
                        .simultaneousGesture(DragGesture().onChanged { _ in
                            pendingRestorePage = nil
                            restoreAdjustment = nil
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
                .onTapGesture {
                    withAnimation(.easeInOut(duration: 0.2)) { chromeVisible.toggle() }
                }
            }

            if chromeVisible {
                topBar.transition(.move(edge: .top).combined(with: .opacity))
            }
        }
        .readerSystemStatusBar(menuVisible: chromeVisible, backgroundColor: .black)
        .onAppear {
            isReaderVisible = true
            syncReadingSession()
        }
        .onChangeCompat(of: scenePhase) { newPhase in
            syncReadingSession(phase: newPhase)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            readingSession.pause()
        }
        .onChangeCompat(of: book.id) { _ in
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
            guard !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.2)) { chromeVisible = false }
        }
        .onDisappear {
            isReaderVisible = false
            readingSession.end()
            save()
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

    private var topBar: some View {
        HStack(spacing: AppSpacing.compact) {
            Button(action: finish) {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 40, height: 40)
                    .appGlass(
                        in: Circle(),
                        fallback: Color.black.opacity(0.5),
                        interactive: true,
                        opaqueFallback: Color(white: 0.14)
                    )
                    .appExpandedHitArea(visibleSize: 40)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("返回书架")
            .accessibilityIdentifier("localComic.back")
            Text(book.title)
                .appFont(size: 16, weight: .semibold)
                .lineLimit(1)
            Spacer(minLength: 0)
            if !pages.isEmpty {
                Text("\(min(currentPage + 1, pages.count))/\(pages.count)")
                    .appFont(size: 13)
                    .monospacedDigit()
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, AppSpacing.standard)
        .padding(.vertical, AppSpacing.small)
        .background(LinearGradient(colors: [.black.opacity(0.75), .black.opacity(0)], startPoint: .top, endPoint: .bottom).ignoresSafeArea())
    }

    private func finish() {
        isReaderVisible = false
        readingSession.end()
        save()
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

    private func save() {
        guard !pages.isEmpty, restored, pendingRestorePage == nil else { return }
        let (chapter, progression) = LocalComicPages.savedPosition(in: pages, page: currentPage)
        let id = book.id
        let offset = readingPosition.fraction
        Task { await library.saveProgress(id: id, chapter: chapter, progression: progression, comicPageOffset: offset, refreshShelf: true) }
    }
}

/// 单页：后台降采样解码，按图片比例占满屏宽。
private struct LocalComicPageView: View {
    let url: URL
    let aspectRatio: CGFloat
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
