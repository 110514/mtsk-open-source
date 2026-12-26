//
//  ComicReaderBridges.swift
//  mtsk
//
//  漫画内容引擎的 SwiftUI 桥接：滚动 / 单页引擎 ↔ 会话（只在页面级事件上与 SwiftUI 交互）。
//

import SwiftUI
import UIKit

/// 滚动引擎桥接（会话直连，SwiftUI 只处理页面级事件）。
@MainActor struct ComicScrollBridgeView: UIViewControllerRepresentable {
    weak var session: ComicReaderViewModel?
    @ObservedObject var settings: ComicReaderSettings
    @Binding var isChromeVisible: Bool
    var comicBackgroundSystemIsDark: Bool = false
    var onTapCenter: () -> Void
    /// 菜单显示时开始滑动：收起菜单，滚动照常进行。
    var onSwipeWhileChromeVisible: () -> Void
    var onRequestChapter: (Int) -> Void

    func makeUIViewController(context: Context) -> ComicReaderScrollEngine {
        let engine = ComicReaderScrollEngine()
        engine.delegate = context.coordinator
        applySettings(to: engine)
        engine.tableView.showsVerticalScrollIndicator = settings.showScrollIndicator
        context.coordinator.engine = engine
        return engine
    }

    func updateUIViewController(_ engine: ComicReaderScrollEngine, context: Context) {
        applySettings(to: engine)
        if engine.tableView.showsVerticalScrollIndicator != settings.showScrollIndicator {
            engine.tableView.showsVerticalScrollIndicator = settings.showScrollIndicator
        }
        context.coordinator.syncContentIfNeeded(engine: engine, session: session)
    }

    /// 装配 / 刷新引擎时共用的会话、外壳与显示偏好。
    private func applySettings(to engine: ComicReaderScrollEngine) {
        engine.session = session
        engine.isChromeVisible = isChromeVisible
        engine.showsDividers = settings.showDividers
        engine.prefetchingEnabled = settings.prefetchingEnabled
        engine.fastScrollEnabled = settings.fastScroll
        engine.chapterHeaderStyle = settings.chapterHeaderStyle
        engine.comicBackground = settings.comicBackground
        engine.comicBackgroundSystemIsDark = comicBackgroundSystemIsDark
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onTapCenter: onTapCenter,
            onSwipeWhileChromeVisible: onSwipeWhileChromeVisible,
            onRequestChapter: onRequestChapter
        )
    }

    @MainActor final class Coordinator: NSObject, ComicReaderScrollEngineDelegate {
        weak var engine: ComicReaderScrollEngine?
        private var loadedChapterKey = ""
        let onTapCenter: () -> Void
        let onSwipeWhileChromeVisible: () -> Void
        let onRequestChapter: (Int) -> Void

        init(
            onTapCenter: @escaping () -> Void,
            onSwipeWhileChromeVisible: @escaping () -> Void,
            onRequestChapter: @escaping (Int) -> Void
        ) {
            self.onTapCenter = onTapCenter
            self.onSwipeWhileChromeVisible = onSwipeWhileChromeVisible
            self.onRequestChapter = onRequestChapter
        }

        func syncContentIfNeeded(engine: ComicReaderScrollEngine, session: ComicReaderViewModel?) {
            guard let session else { return }
            let key = session.windowContentSignature(
                session.scrollWindowIndices(around: session.currentChapterIndex),
                tracksLoadState: true
            )

            let didKeyChange = (key != loadedChapterKey)
            // 阅读进度跨章不等于内容变更。显式导航仍须重建连续区间，
            // 因为同一窗口中可能隔着尚未加载的章节。
            if didKeyChange || session.programmaticNavigationTarget != nil {
                loadedChapterKey = key
                engine.reload(rows: Self.scrollRows(for: session), forNavigation: session.programmaticNavigationTarget != nil)
            }

            if let target = session.programmaticNavigationTarget {
                session.programmaticNavigationTarget = nil
                engine.scrollToRow(
                    chapterIndex: target.chapterIndex,
                    pageIndex: target.pageIndex,
                    progressInPage: target.progressInPage,
                    animated: false
                )
            }
        }

        static func scrollRows(for session: ComicReaderViewModel) -> [ComicScrollRow] {
            let window = session.scrollWindowIndices(around: session.currentChapterIndex)
            guard let current = window.firstIndex(of: session.currentChapterIndex),
                  session.currentManifest != nil else { return [] }
            var first = current
            var last = current
            while first > 0, session.manifest(chapterIndex: window[first - 1]) != nil { first -= 1 }
            while last + 1 < window.count, session.manifest(chapterIndex: window[last + 1]) != nil { last += 1 }
            var rows: [ComicScrollRow] = []
            if first > 0 {
                let index = window[first - 1]
                rows.append(.chapterStatus(chapterIndex: index, isPrevious: true, state: session.chapterLoadState(at: index)))
            }
            // Join only a contiguous run. An unavailable middle chapter must not
            // silently disappear just because a later prefetch finished first.
            for position in first...last {
                let index = window[position]
                if let manifest = session.manifest(chapterIndex: index) {
                    rows += manifest.pages.map { .page(chapterIndex: index, page: $0) }
                }
            }
            if last + 1 < window.count {
                let index = window[last + 1]
                rows.append(.chapterStatus(chapterIndex: index, isPrevious: false, state: session.chapterLoadState(at: index)))
            } else if session.isLastChapter(window[last]) {
                rows.append(.bookEnd(chapterIndex: window[last]))
            }
            return rows
        }

        func scrollEngineDidTapCenter(_ engine: ComicReaderScrollEngine) { onTapCenter() }
        func scrollEngineDidBeginSwipe(_ engine: ComicReaderScrollEngine) { onSwipeWhileChromeVisible() }
        func scrollEngine(_ engine: ComicReaderScrollEngine, didRequestChapter index: Int) { onRequestChapter(index) }
    }
}

/// 单页引擎桥接。
@MainActor struct ComicPageBridgeView: UIViewControllerRepresentable {
    weak var session: ComicReaderViewModel?
    @Binding var isChromeVisible: Bool
    /// 反转翻页方向与卡片模式来自漫画设置，变更由上层 `.id` 重建引擎；背景色原地刷新。
    var isRightToLeft: Bool = false
    var isCardMode: Bool = false
    var comicBackground: ComicBackgroundColor = .system
    var comicBackgroundSystemIsDark: Bool = false
    var onTapCenter: () -> Void
    /// 菜单显示时开始滑动翻页：收起菜单，翻页照常进行。
    var onSwipeWhileChromeVisible: () -> Void

    func makeUIViewController(context: Context) -> ComicReaderPageEngine {
        let engine = ComicReaderPageEngine()
        engine.delegate = context.coordinator
        apply(to: engine)
        context.coordinator.engine = engine
        return engine
    }

    func updateUIViewController(_ engine: ComicReaderPageEngine, context: Context) {
        apply(to: engine)
        context.coordinator.syncContentIfNeeded(engine: engine, session: session)
    }

    private func apply(to engine: ComicReaderPageEngine) {
        engine.session = session
        engine.isChromeVisible = isChromeVisible
        engine.isRightToLeft = isRightToLeft
        engine.isCardMode = isCardMode
        engine.comicBackground = comicBackground
        engine.comicBackgroundSystemIsDark = comicBackgroundSystemIsDark
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapCenter: onTapCenter, onSwipeWhileChromeVisible: onSwipeWhileChromeVisible)
    }

    @MainActor final class Coordinator: NSObject, ComicReaderPageEngineDelegate {
        weak var engine: ComicReaderPageEngine?
        private var loadedKey = ""
        let onTapCenter: () -> Void
        let onSwipeWhileChromeVisible: () -> Void

        init(onTapCenter: @escaping () -> Void, onSwipeWhileChromeVisible: @escaping () -> Void) {
            self.onTapCenter = onTapCenter
            self.onSwipeWhileChromeVisible = onSwipeWhileChromeVisible
        }

        func syncContentIfNeeded(engine: ComicReaderPageEngine, session: ComicReaderViewModel?) {
            guard let session else { return }
            let window = session.windowIndices(around: session.currentChapterIndex)
            let key = session.windowContentSignature(window, tracksLoadState: false)

            let didKeyChange = (key != loadedKey)
            if didKeyChange {
                loadedKey = key
                engine.reload(pages: session.bufferedPages(in: window))
            }

            if let target = session.programmaticNavigationTarget {
                session.programmaticNavigationTarget = nil
                engine.showPage(chapterIndex: target.chapterIndex, pageIndex: target.pageIndex, animated: false)
            }
        }

        func pageEngineDidTapCenter(_ engine: ComicReaderPageEngine) { onTapCenter() }
        func pageEngineDidBeginSwipe(_ engine: ComicReaderPageEngine) { onSwipeWhileChromeVisible() }
    }
}
