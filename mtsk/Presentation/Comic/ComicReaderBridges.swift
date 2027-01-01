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
    /// 底栏状态行所在高度（自屏幕底边起算，含安全区）：引擎据此判断浮层文字该用亮字还是暗字。
    var statusProbeBottomInset: CGFloat = 0
    var allowsCustomSwipeGestures: Bool = false
    var supportedCustomSwipeActions: Set<ReaderSwipeGestureAction> = ReaderSwipeGestureConfiguration.comicOnlineSupportedActions
    var onTapCenter: () -> Void
    /// 菜单显示时开始滑动：收起菜单，滚动照常进行。
    var onSwipeWhileChromeVisible: () -> Void = {}
    var onRequestChapter: (Int) -> Void
    var onSwipeHintChange: (ReaderSwipeGestureHintState?) -> Void = { _ in }
    var onCustomSwipeGesture: (ReaderSwipeDirection, ReaderSwipeGestureAction) -> Void = { _, _ in }

    func makeUIViewController(context: Context) -> ComicReaderScrollEngine {
        let engine = ComicReaderScrollEngine()
        engine.delegate = context.coordinator
        applySettings(to: engine)
        engine.tableView.showsVerticalScrollIndicator = settings.showScrollIndicator
        context.coordinator.engine = engine
        return engine
    }

    func updateUIViewController(_ engine: ComicReaderScrollEngine, context: Context) {
        context.coordinator.onSwipeHintChange = onSwipeHintChange
        context.coordinator.onCustomSwipeGesture = onCustomSwipeGesture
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
        engine.allowsCustomSwipeGestures = allowsCustomSwipeGestures
        engine.supportedCustomSwipeActions = supportedCustomSwipeActions
        engine.showsDividers = settings.showDividers
        engine.prefetchingEnabled = settings.prefetchingEnabled
        engine.fastScrollEnabled = settings.fastScroll
        engine.chapterHeaderStyle = settings.chapterHeaderStyle
        engine.comicBackground = settings.comicBackground
        engine.comicBackgroundSystemIsDark = comicBackgroundSystemIsDark
        engine.statusProbeBottomInset = statusProbeBottomInset
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onTapCenter: onTapCenter,
            onSwipeWhileChromeVisible: onSwipeWhileChromeVisible,
            onRequestChapter: onRequestChapter,
            onSwipeHintChange: onSwipeHintChange,
            onCustomSwipeGesture: onCustomSwipeGesture
        )
    }

    @MainActor final class Coordinator: NSObject, ComicReaderScrollEngineDelegate {
        weak var engine: ComicReaderScrollEngine?
        private var loadedChapterKey = ""
        let onTapCenter: () -> Void
        let onSwipeWhileChromeVisible: () -> Void
        let onRequestChapter: (Int) -> Void
        var onSwipeHintChange: (ReaderSwipeGestureHintState?) -> Void
        var onCustomSwipeGesture: (ReaderSwipeDirection, ReaderSwipeGestureAction) -> Void

        init(
            onTapCenter: @escaping () -> Void,
            onSwipeWhileChromeVisible: @escaping () -> Void,
            onRequestChapter: @escaping (Int) -> Void,
            onSwipeHintChange: @escaping (ReaderSwipeGestureHintState?) -> Void,
            onCustomSwipeGesture: @escaping (ReaderSwipeDirection, ReaderSwipeGestureAction) -> Void
        ) {
            self.onTapCenter = onTapCenter
            self.onSwipeWhileChromeVisible = onSwipeWhileChromeVisible
            self.onRequestChapter = onRequestChapter
            self.onSwipeHintChange = onSwipeHintChange
            self.onCustomSwipeGesture = onCustomSwipeGesture
        }

        func syncContentIfNeeded(engine: ComicReaderScrollEngine, session: ComicReaderViewModel?) {
            guard let session else { return }
            let key = session.windowContentSignature(
                session.scrollWindowIndices(around: session.currentChapterIndex),
                tracksLoadState: true
            )

            let didKeyChange = (key != loadedChapterKey)
            // 阅读进度跨章不等于内容变更；签名里已含未加载章节的占位，同一窗口隔着
            // 空章的缺口不会漏，所以只在签名真的变了才重建连续区间。同章拖动进度条
            // 只是位置变化，重建会丢掉行高和已上屏的图，看着就是从白屏重新加载。
            if didKeyChange {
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
        func scrollEngine(_ engine: ComicReaderScrollEngine, didUpdateSwipeHint state: ReaderSwipeGestureHintState?) {
            onSwipeHintChange(state)
        }
        func scrollEngine(
            _ engine: ComicReaderScrollEngine,
            didTriggerSwipeGesture direction: ReaderSwipeDirection,
            action: ReaderSwipeGestureAction
        ) {
            onCustomSwipeGesture(direction, action)
        }
    }
}

/// 单页引擎桥接。
@MainActor struct ComicPageBridgeView: UIViewControllerRepresentable {
    weak var session: ComicReaderViewModel?
    @Binding var isChromeVisible: Bool
    /// 反转翻页方向与卡片模式来自漫画设置，变更由上层 `.id` 重建引擎；背景色原地刷新。
    var isRightToLeft: Bool = false
    var isCardMode: Bool = false
    var spreadMode: ComicSpreadMode = .single
    /// 封面对齐：每章第一页单独占屏。变更由引擎重新分组，不需要重建引擎。
    var spreadAlignsChapterFirstPage: Bool = false
    var viewportInsets = EdgeInsets()
    var comicBackground: ComicBackgroundColor = .system
    var comicBackgroundSystemIsDark: Bool = false
    /// 底栏状态行所在高度（自屏幕底边起算，含安全区）：引擎据此判断浮层文字该用亮字还是暗字。
    var statusProbeBottomInset: CGFloat = 0
    var allowsCustomSwipeGestures: Bool = false
    var supportedCustomSwipeActions: Set<ReaderSwipeGestureAction> = ReaderSwipeGestureConfiguration.comicOnlineSupportedActions
    var onTapCenter: () -> Void
    /// 菜单显示时开始滑动翻页：收起菜单，翻页照常进行。
    var onSwipeWhileChromeVisible: () -> Void = {}
    var onSwipeHintChange: (ReaderSwipeGestureHintState?) -> Void = { _ in }
    var onCustomSwipeGesture: (ReaderSwipeDirection, ReaderSwipeGestureAction) -> Void = { _, _ in }

    func makeUIViewController(context: Context) -> ComicReaderPageEngine {
        let engine = ComicReaderPageEngine()
        engine.delegate = context.coordinator
        apply(to: engine)
        context.coordinator.engine = engine
        return engine
    }

    func updateUIViewController(_ engine: ComicReaderPageEngine, context: Context) {
        context.coordinator.onSwipeHintChange = onSwipeHintChange
        context.coordinator.onCustomSwipeGesture = onCustomSwipeGesture
        apply(to: engine)
        context.coordinator.syncContentIfNeeded(engine: engine, session: session)
    }

    private func apply(to engine: ComicReaderPageEngine) {
        engine.session = session
        engine.isChromeVisible = isChromeVisible
        engine.allowsCustomSwipeGestures = allowsCustomSwipeGestures
        engine.supportedCustomSwipeActions = supportedCustomSwipeActions
        engine.isRightToLeft = isRightToLeft
        engine.isCardMode = isCardMode
        engine.spreadMode = spreadMode
        engine.spreadAlignsChapterFirstPage = spreadAlignsChapterFirstPage
        engine.horizontalViewportInsets = UIEdgeInsets(top: 0, left: viewportInsets.leading, bottom: 0, right: viewportInsets.trailing)
        engine.comicBackground = comicBackground
        engine.comicBackgroundSystemIsDark = comicBackgroundSystemIsDark
        engine.statusProbeBottomInset = statusProbeBottomInset
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(
            onTapCenter: onTapCenter,
            onSwipeWhileChromeVisible: onSwipeWhileChromeVisible,
            onSwipeHintChange: onSwipeHintChange,
            onCustomSwipeGesture: onCustomSwipeGesture
        )
    }

    @MainActor final class Coordinator: NSObject, ComicReaderPageEngineDelegate {
        weak var engine: ComicReaderPageEngine?
        private var loadedKey = ""
        let onTapCenter: () -> Void
        let onSwipeWhileChromeVisible: () -> Void
        var onSwipeHintChange: (ReaderSwipeGestureHintState?) -> Void
        var onCustomSwipeGesture: (ReaderSwipeDirection, ReaderSwipeGestureAction) -> Void

        init(
            onTapCenter: @escaping () -> Void,
            onSwipeWhileChromeVisible: @escaping () -> Void,
            onSwipeHintChange: @escaping (ReaderSwipeGestureHintState?) -> Void,
            onCustomSwipeGesture: @escaping (ReaderSwipeDirection, ReaderSwipeGestureAction) -> Void
        ) {
            self.onTapCenter = onTapCenter
            self.onSwipeWhileChromeVisible = onSwipeWhileChromeVisible
            self.onSwipeHintChange = onSwipeHintChange
            self.onCustomSwipeGesture = onCustomSwipeGesture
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
        func pageEngine(_ engine: ComicReaderPageEngine, didUpdateSwipeHint state: ReaderSwipeGestureHintState?) {
            onSwipeHintChange(state)
        }
        func pageEngine(
            _ engine: ComicReaderPageEngine,
            didTriggerSwipeGesture direction: ReaderSwipeDirection,
            action: ReaderSwipeGestureAction
        ) {
            onCustomSwipeGesture(direction, action)
        }
    }
}
