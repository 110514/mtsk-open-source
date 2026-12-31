import UIKit
import UIKit.UIGestureRecognizerSubclass
import XCTest
@testable import mtsk

/// 平移连点跨到未预排章节：余量绑定在该次章节请求上，加载成功且目标边界页
/// 真正落定后才继续；加载失败或手动跳页时丢弃。
@MainActor
final class ReaderSlideChapterLoadTests: XCTestCase {
    private final class MockPageTurnPanGestureRecognizer: UIPanGestureRecognizer {
        private var mockState: UIGestureRecognizer.State = .possible
        var mockTranslation: CGPoint = .zero
        var mockVelocity: CGPoint = .zero

        override var state: UIGestureRecognizer.State {
            get { mockState }
            set { mockState = newValue }
        }

        override func translation(in view: UIView?) -> CGPoint { mockTranslation }
        override func velocity(in view: UIView?) -> CGPoint { mockVelocity }
    }
    @MainActor
    private final class ChapterEdgeDelegate: NSObject, MTSKReadPageContainerDelegate {
        var onNext: (() -> Void)?
        var onPrevious: (() -> Void)?
        var onReport: ((Int, Int) -> Void)?
        private(set) var navigationStarts = 0

        func pageContainerDidBeginUserNavigation(_ container: MTSKReadPageContainer) {
            navigationStarts += 1
        }

        func pageContainer(
            _ container: MTSKReadPageContainer,
            didChangeToPageIndex pageIndex: Int,
            inChapter chapterIndex: Int
        ) {
            onReport?(chapterIndex, pageIndex)
        }

        func pageContainerDidRequestNextChapter(_ container: MTSKReadPageContainer) {
            onNext?()
        }

        func pageContainerDidRequestPreviousChapter(_ container: MTSKReadPageContainer) {
            onPrevious?()
        }
        func pageContainerDidTapCenter(_ container: MTSKReadPageContainer) {}
        func pageContainer(_ container: MTSKReadPageContainer, didSelectText text: String) {}
    }

    private var window: UIWindow!

    override func tearDown() {
        window?.isHidden = true
        window = nil
        super.tearDown()
    }

    func testBurstAcrossDelayedNextChapterResumesEveryTurn() {
        let (container, delegate) = makeSecondToLastPage()
        var remaining: Int?
        tripleTapAndWaitForChapter(container, delegate) { container, request in
            request.target = 1
            remaining = request.turns.distance
            container.slideLoad.finish(request, success: true)
        }
        // 三次点按：本章末页一步，下一章两页各一步。
        XCTAssertEqual(remaining, 2)
        XCTAssertNotNil(container.slideLoad.pending)
        XCTAssertEqual(container.currentChapterIndex, 0)
        XCTAssertEqual(container.currentPageIndex, 2)

        let finished = expectation(description: "remaining turns landed in chapter 2")
        delegate.onReport = { chapter, page in
            if chapter == 1, page == 1 { finished.fulfill() }
        }
        container.setChapterPages(
            models: models(chapter: 1, count: 3), chapterIndex: 1,
            initialPageIndex: 0, animated: false
        )
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(container.currentChapterIndex, 1)
        XCTAssertEqual(container.currentPageIndex, 1)
        XCTAssertNil(container.slideLoad.pending)
    }

    func testRemainingTurnsResumeWhenBoundaryLandsBeforeLoadSucceeds() {
        let (container, delegate) = makeSecondToLastPage()
        var requested: ReaderPageTurnPolicy.SlideChapterLoad.Request?
        tripleTapAndWaitForChapter(container, delegate) { _, request in
            request.target = 1
            requested = request
        }
        guard let request = requested else {
            XCTFail("missing next-chapter request")
            return
        }

        let boundaryLanded = expectation(description: "target chapter first page landed")
        delegate.onReport = { chapter, page in
            if chapter == 1, page == 0 { boundaryLanded.fulfill() }
        }
        container.setChapterPages(
            models: models(chapter: 1, count: 3), chapterIndex: 1,
            initialPageIndex: 0, animated: false
        )
        wait(for: [boundaryLanded], timeout: 5)
        // 尚未收到加载成功，不能提前扣掉余量，也不能继续翻页。
        XCTAssertTrue(container.slideLoad.pending === request)
        XCTAssertEqual(container.currentChapterIndex, 1)
        XCTAssertEqual(container.currentPageIndex, 0)

        let finished = expectation(description: "remaining turn resumed after success")
        delegate.onReport = { chapter, page in
            if chapter == 1, page == 1 { finished.fulfill() }
        }
        container.slideLoad.finish(request, success: true)
        wait(for: [finished], timeout: 5)
        XCTAssertEqual(container.currentPageIndex, 1)
        XCTAssertNil(container.slideLoad.pending)
    }

    func testFailedChapterLoadDropsRemainingTurns() {
        let (container, delegate) = makeSecondToLastPage()
        tripleTapAndWaitForChapter(container, delegate) { container, request in
            request.target = 1
            container.slideLoad.finish(request, success: false)
        }
        XCTAssertNil(container.slideLoad.pending)
        XCTAssertEqual(container.currentChapterIndex, 0)
        XCTAssertEqual(container.currentPageIndex, 2)
        let settle = expectation(description: "no further turns after failure")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { settle.fulfill() }
        wait(for: [settle], timeout: 2)
        XCTAssertEqual(container.currentChapterIndex, 0)
        XCTAssertEqual(container.currentPageIndex, 2)
    }

    func testManualJumpDropsPendingChapterTurns() {
        let (container, delegate) = makeSecondToLastPage()
        tripleTapAndWaitForChapter(container, delegate) { _, request in
            request.target = 1
        }
        XCTAssertNotNil(container.slideLoad.pending)

        let jumped = expectation(description: "manual jump landed")
        delegate.onReport = { chapter, page in
            if chapter == 0, page == 0 { jumped.fulfill() }
        }
        container.gotoPage(at: 0, animated: false)
        wait(for: [jumped], timeout: 5)
        XCTAssertNil(container.slideLoad.pending)

        // 即使旧章节请求稍后把下一章呈上来，也不能恢复已经丢弃的余量。
        let landed = expectation(description: "late chapter landed")
        delegate.onReport = { chapter, page in
            if chapter == 1, page == 0 { landed.fulfill() }
        }
        container.setChapterPages(
            models: models(chapter: 1, count: 3), chapterIndex: 1,
            initialPageIndex: 0, animated: false
        )
        wait(for: [landed], timeout: 5)
        let settle = expectation(description: "discarded turns stay discarded")
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { settle.fulfill() }
        wait(for: [settle], timeout: 2)
        XCTAssertEqual(container.currentChapterIndex, 1)
        XCTAssertEqual(container.currentPageIndex, 0)
        XCTAssertNil(container.slideLoad.pending)
    }

    // MARK: - Reduce motion & chapter boundary integration

    func testPageCurlFollowSystemReduceMotionTogglesFallbackAndNativePans() {
        let container = MTSKReadPageContainer.create(turnPageType: 1)
        let frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let window = UIWindow(frame: frame)
        window.rootViewController = container
        window.makeKeyAndVisible()
        container.view.layoutIfNeeded()
        self.window = window

        container.systemReduceMotionOverride = true
        XCTAssertTrue(container.followsSystemReduceMotion)
        XCTAssertTrue(container.motionPolicy.effectiveReduceMotion)
        XCTAssertNotNil(container.pageTurnPanGesture)
        XCTAssertEqual(container.pageTurnPanGesture?.isEnabled, true)
        let builtInPans = container.gestureRecognizers.compactMap { $0 as? UIPanGestureRecognizer }
        XCTAssertTrue(builtInPans.allSatisfy { !$0.isEnabled })

        container.followsSystemReduceMotion = false
        XCTAssertFalse(container.motionPolicy.effectiveReduceMotion)
        XCTAssertNil(container.pageTurnPanGesture)
        XCTAssertTrue(builtInPans.allSatisfy(\.isEnabled))
        XCTAssertTrue(container.motionPolicy.animatesTapAndProgrammatic)

        container.pageTurnAnimationEnabled = false
        XCTAssertTrue(container.motionPolicy.animatesSwipes)
        XCTAssertFalse(container.motionPolicy.animatesTapAndProgrammatic)
        XCTAssertNil(container.pageTurnPanGesture)
    }

    func testLightWipeReduceMotionNeverAppliesTranslucentCrossfade() {
        let width: CGFloat = 390
        let height: CGFloat = 844
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        scrollView.contentSize = CGSize(width: width * 3, height: height)
        scrollView.contentOffset = CGPoint(x: 200, y: 0)

        let leftPage = UIView(frame: CGRect(x: 50, y: 0, width: width, height: height))
        leftPage.addSubview(UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 10)))
        let rightPage = UIView(frame: CGRect(x: 440, y: 0, width: width, height: height))
        rightPage.addSubview(UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 10)))
        scrollView.addSubview(leftPage)
        scrollView.addSubview(rightPage)

        let coordinator = MTSKLightWipeLayerCoordinator()
        // 正常模式下应为迁入页建立羽化遮罩
        coordinator.apply(
            in: scrollView,
            backgroundLuminance: 0.85,
            currentVisibleVCView: leftPage,
            reduceMotion: false
        )
        XCTAssertNotNil(rightPage.layer.mask)

        // 减弱动态效果下必须清除遮罩并保持双页不透明、无偏移，禁止整页半透明叠字
        coordinator.apply(
            in: scrollView,
            backgroundLuminance: 0.85,
            currentVisibleVCView: leftPage,
            reduceMotion: true
        )
        XCTAssertNil(leftPage.layer.mask)
        XCTAssertNil(rightPage.layer.mask)
        XCTAssertEqual(leftPage.layer.opacity, 1)
        XCTAssertEqual(rightPage.layer.opacity, 1)
        XCTAssertEqual(leftPage.transform, .identity)
        XCTAssertEqual(rightPage.transform, .identity)
        XCTAssertEqual(leftPage.layer.zPosition, 0)
        XCTAssertEqual(rightPage.layer.zPosition, 0)
    }

    func testEnablingReduceMotionCleansResidualPaperAndLightWipeEffects() {
        for mode in [MTSKReadPageContainer.paperTurnPageType, MTSKReadPageContainer.lightWipeTurnPageType] {
            let container = MTSKReadPageContainer.create(turnPageType: mode)
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = container
            window.makeKeyAndVisible()
            container.view.layoutIfNeeded()
            self.window = window

            container.systemReduceMotionOverride = true
            container.followsSystemReduceMotion = false

            let scrollView = container.view.subviews.compactMap { $0 as? UIScrollView }.first
            let syntheticPage = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            syntheticPage.transform = CGAffineTransform(translationX: -120, y: 0)
            syntheticPage.layer.zPosition = 2
            syntheticPage.layer.shadowOpacity = 0.3
            syntheticPage.layer.opacity = 0.5
            scrollView?.addSubview(syntheticPage)

            container.followsSystemReduceMotion = true
            XCTAssertEqual(syntheticPage.transform, .identity)
            XCTAssertEqual(syntheticPage.layer.zPosition, 0)
            if mode == MTSKReadPageContainer.paperTurnPageType {
                XCTAssertEqual(syntheticPage.layer.shadowOpacity, 0)
                XCTAssertNil(syntheticPage.layer.shadowPath)
            } else {
                XCTAssertEqual(syntheticPage.layer.opacity, 1)
                XCTAssertNil(syntheticPage.layer.mask)
            }
        }
    }

    func testReducedMotionChapterBoundaryRequestsAndCachedAdvance() {
        let container = MTSKReadPageContainer.create(turnPageType: 1)
        container.systemReduceMotionOverride = true
        let delegate = ChapterEdgeDelegate()
        container.pageDelegate = delegate
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = container
        window.makeKeyAndVisible()
        container.view.layoutIfNeeded()
        self.window = window

        let landed = expectation(description: "single-page chapter landed")
        delegate.onReport = { chapter, page in
            if chapter == 0, page == 0 { landed.fulfill() }
        }
        container.setChapterPages(models: models(chapter: 0, count: 1), chapterIndex: 0, initialPageIndex: 0, animated: false)
        wait(for: [landed], timeout: 5)
        delegate.onReport = nil

        let prevRequested = expectation(description: "previous chapter requested when uncached")
        delegate.onPrevious = { prevRequested.fulfill() }
        container.gotoPreviousPage(animated: false)
        wait(for: [prevRequested], timeout: 2)

        let nextRequested = expectation(description: "next chapter requested when uncached")
        delegate.onNext = { nextRequested.fulfill() }
        container.gotoNextPage(animated: false)
        wait(for: [nextRequested], timeout: 2)

        // 同一目录中间隔着卷头和导航项，只有索引 4 是可读邻章。
        let nextPages = models(chapter: 4, count: 2)
        container.chapterWindow = { center in
            ReaderChapterWindow(center: center, previous: .boundary,
                                next: .ready(index: 4, id: nextPages[0].chapterID))
        }
        container.setAdjacentPages([1: models(chapter: 1, count: 2), 4: nextPages])
        XCTAssertFalse(container.hasPreparedAutomaticPage(nextChapterIndex: 1))
        XCTAssertTrue(container.hasPreparedAutomaticPage(nextChapterIndex: 4))
        let advanced = expectation(description: "advanced into cached next chapter page 0")
        delegate.onReport = { chapter, page in
            if chapter == 4, page == 0 { advanced.fulfill() }
        }
        container.gotoNextPage(animated: false)
        wait(for: [advanced], timeout: 5)
        XCTAssertEqual(container.currentChapterIndex, 4)
        XCTAssertEqual(container.currentPageIndex, 0)
    }

    func testCachedNeighborRevokedOrReplacedDuringInteractiveTurn() throws {
        for replace in [false, true] {
            let container = MTSKReadPageContainer.create(turnPageType: 1)
            let delegate = ChapterEdgeDelegate()
            container.pageDelegate = delegate
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            self.window = window
            window.rootViewController = container
            window.makeKeyAndVisible()
            container.view.layoutIfNeeded()
            func page(_ index: Int, _ id: String) -> MTSKPageViewModel {
                MTSKPageViewModel(chapterIndex: index, chapterTitle: id, chapterID: id,
                    pageIndex: 0, totalPages: 1, attributedString: NSAttributedString(string: id))
            }
            var target: ReaderChapterWindow.Neighbor = .ready(index: 4, id: "A")
            container.chapterWindow = { index in
                ReaderChapterWindow(center: index, previous: index == 4 ? .ready(index: 0, id: "origin") : .boundary,
                                    next: index == 0 ? target : .boundary)
            }
            let opened = expectation(description: "origin")
            delegate.onReport = { _, _ in opened.fulfill() }
            container.setChapterPages(models: [page(0, "origin")], chapterIndex: 0, initialPageIndex: 0)
            wait(for: [opened], timeout: 3)
            delegate.onReport = nil
            container.setAdjacentPages([4: [page(4, "A")]])
            let origin = try XCTUnwrap(container.currentVisiblePageVC)
            // 双面仿真先返回当前页背面，再返回相邻内容页。
            func nextContent(after page: UIViewController) -> UIViewController? {
                guard let back = container.pageViewController(container, viewControllerAfter: page) else { return nil }
                return container.pageViewController(container, viewControllerAfter: back)
            }
            let stale = try XCTUnwrap(nextContent(after: origin) as? MTSKReadPageViewController)
            XCTAssertEqual(stale.pageModel?.chapterID, "A")
            container.pageViewController(container, willTransitionTo: [stale])
            target = replace ? .ready(index: 4, id: "B") : .boundary
            container.setAdjacentPages(replace ? [4: [page(4, "B")]] : [:])
            container.setViewControllers([stale], direction: .forward, animated: false)
            let restored = expectation(description: "reject stale A")
            delegate.onReport = { chapter, _ in
                XCTAssertEqual(chapter, 0)
                restored.fulfill()
            }
            container.pageViewController(container, didFinishAnimating: true,
                                         previousViewControllers: [origin], transitionCompleted: true)
            wait(for: [restored], timeout: 3)
            delegate.onReport = nil
            let visible = try XCTUnwrap(container.currentVisiblePageVC)
            XCTAssertEqual(visible.pageModel?.chapterID, "origin")
            let next = nextContent(after: visible)
            if replace {
                let replacement = try XCTUnwrap(next as? MTSKReadPageViewController)
                XCTAssertEqual(replacement.pageModel?.chapterID, "B")
                let reverse = try XCTUnwrap(container.pageViewController(container, viewControllerBefore: replacement))
                let back = container.pageViewController(container, viewControllerBefore: reverse)
                XCTAssertEqual((back as? MTSKReadPageViewController)?.pageModel?.chapterID, "origin")
            } else {
                XCTAssertNil(next)
            }
        }
    }

    func testLightWipeLayoutDuringProgrammaticTurnPreservesProgrammaticState() {
        let container = MTSKReadPageContainer.create(turnPageType: MTSKReadPageContainer.lightWipeTurnPageType)
        container.systemReduceMotionOverride = false
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = container
        window.makeKeyAndVisible()
        container.view.layoutIfNeeded()
        self.window = window

        let dummyTarget = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        container.lightWipeCoordinator.programmaticDirection = .forward
        container.lightWipeCoordinator.programmaticTargetVCView = dummyTarget

        // 正常动画期间重新布局不应清除程序化翻页方向与目标视图
        container.viewDidLayoutSubviews()
        container.updatePageTurnInteraction()
        XCTAssertEqual(container.lightWipeCoordinator.programmaticDirection, .forward)
        XCTAssertTrue(container.lightWipeCoordinator.programmaticTargetVCView === dummyTarget)

        // 切换进入减弱动态效果时必须清理
        container.systemReduceMotionOverride = true
        XCTAssertNil(container.lightWipeCoordinator.programmaticDirection)
        XCTAssertNil(container.lightWipeCoordinator.programmaticTargetVCView)
    }

    func testReducedMotionPanGestureDispatchesInChapterAndBoundaryPageTurns() {
        let container = MTSKReadPageContainer.create(turnPageType: 1)
        container.systemReduceMotionOverride = true
        let delegate = ChapterEdgeDelegate()
        container.pageDelegate = delegate
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = container
        window.makeKeyAndVisible()
        container.view.layoutIfNeeded()
        self.window = window

        guard let fallbackPan = container.pageTurnPanGesture else {
            return XCTFail("Expected fallback pageTurnPanGesture in reduced-motion pageCurl mode")
        }
        XCTAssertTrue(fallbackPan.isEnabled)
        XCTAssertTrue(fallbackPan.delegate === container)
        XCTAssertEqual(fallbackPan.maximumNumberOfTouches, 1)

        let initialLanded = expectation(description: "chapter 0 page 0 landed")
        delegate.onReport = { chapter, page in
            if chapter == 0, page == 0 { initialLanded.fulfill() }
        }
        container.setChapterPages(models: models(chapter: 0, count: 3), chapterIndex: 0, initialPageIndex: 0, animated: false)
        wait(for: [initialLanded], timeout: 5)
        delegate.onReport = nil

        let pan = MockPageTurnPanGestureRecognizer()
        func sendSwipe(points: [(CGPoint, CGPoint)], endState: UIGestureRecognizer.State = .ended) {
            guard let first = points.first else { return }
            pan.mockTranslation = first.0
            pan.mockVelocity = first.1
            pan.state = .began
            container.handlePageTurnPan(pan)
            for point in points.dropFirst().dropLast() {
                pan.mockTranslation = point.0
                pan.mockVelocity = point.1
                pan.state = .changed
                container.handlePageTurnPan(pan)
            }
            let last = points.last ?? first
            pan.mockTranslation = last.0
            pan.mockVelocity = last.1
            pan.state = endState
            container.handlePageTurnPan(pan)
        }

        // 1. 首页未缓存上一章时向后滑应请求上一章
        let prevRequested = expectation(description: "previous chapter requested via pan")
        delegate.onPrevious = { prevRequested.fulfill() }
        sendSwipe(points: [(CGPoint(x: 10, y: 0), .zero), (CGPoint(x: 70, y: 0), .zero)])
        wait(for: [prevRequested], timeout: 2)
        delegate.onPrevious = nil

        // 2. 短距离快速滑动（-40pt @ -520pt/s）应翻到第 1 页
        let fastLanded = expectation(description: "fast short swipe turned 0 -> 1")
        delegate.onReport = { chapter, page in
            if chapter == 0, page == 1 { fastLanded.fulfill() }
        }
        sendSwipe(points: [(CGPoint(x: -10, y: 0), CGPoint(x: -400, y: 0)), (CGPoint(x: -40, y: 0), CGPoint(x: -520, y: 0))])
        wait(for: [fastLanded], timeout: 5)
        delegate.onReport = nil

        // 3. 慢滑（-70pt @ 0pt/s）应翻到第 2 页
        let slowLanded = expectation(description: "slow swipe turned 1 -> 2")
        delegate.onReport = { chapter, page in
            if chapter == 0, page == 2 { slowLanded.fulfill() }
        }
        sendSwipe(points: [(CGPoint(x: -10, y: 0), .zero), (CGPoint(x: -70, y: 0), .zero)])
        wait(for: [slowLanded], timeout: 5)
        delegate.onReport = nil

        // 章末停在原页也可能是错误地发起了下一章请求。检查请求、进度回调及实际可见页。
        let startsBeforeCancel = delegate.navigationStarts
        let visibleBeforeCancel = container.currentVisiblePageVC?.pageModel
        XCTAssertNotNil(visibleBeforeCancel)
        delegate.onNext = { XCTFail("回拖或取消不能请求下一章") }
        delegate.onPrevious = { XCTFail("回拖不能触发反向跨章") }
        delegate.onReport = { _, _ in XCTFail("取消后不应写入新阅读位置") }
        sendSwipe(points: [(CGPoint(x: -5, y: 0), .zero), (CGPoint(x: -10, y: 0), .zero)])
        sendSwipe(points: [
            (CGPoint(x: -20, y: 0), .zero),
            (CGPoint(x: -120, y: 0), .zero),
            (CGPoint(x: -65, y: 0), CGPoint(x: 300, y: 0))
        ])
        sendSwipe(points: [(CGPoint(x: -20, y: 0), .zero), (CGPoint(x: -100, y: 0), .zero)], endState: .cancelled)
        // 同一次拖动越过起点，反向速度达到快滑条件也不能误退一页。
        sendSwipe(points: [
            (CGPoint(x: -20, y: 0), .zero),
            (CGPoint(x: -120, y: 0), .zero),
            (CGPoint(x: 15, y: 0), CGPoint(x: 600, y: 0))
        ])
        XCTAssertEqual(delegate.navigationStarts, startsBeforeCancel)
        XCTAssertEqual(container.currentVisiblePageVC?.pageModel, visibleBeforeCancel)
        XCTAssertEqual(container.currentChapterIndex, 0)
        XCTAssertEqual(container.currentPageIndex, 2)
        delegate.onPrevious = nil
        delegate.onReport = nil

        // 5. 末页未缓存下一章时向前滑应请求下一章
        let nextRequested = expectation(description: "next chapter requested via pan")
        delegate.onNext = { nextRequested.fulfill() }
        sendSwipe(points: [(CGPoint(x: -10, y: 0), .zero), (CGPoint(x: -70, y: 0), .zero)])
        wait(for: [nextRequested], timeout: 2)
        XCTAssertEqual(delegate.navigationStarts, startsBeforeCancel + 1)
        delegate.onNext = nil

        // 6. 注入下一章缓存后滑动应无缝跨到下一章第 0 页，再回滑回到本章末页
        container.setAdjacentPages([1: models(chapter: 1, count: 2)])
        let nextChapterLanded = expectation(description: "pan crossed into cached chapter 1 page 0")
        delegate.onReport = { chapter, page in
            if chapter == 1, page == 0 { nextChapterLanded.fulfill() }
        }
        sendSwipe(points: [(CGPoint(x: -10, y: 0), .zero), (CGPoint(x: -70, y: 0), .zero)])
        wait(for: [nextChapterLanded], timeout: 5)
        delegate.onReport = nil

        let backChapterLanded = expectation(description: "pan crossed back into chapter 0 page 2")
        delegate.onReport = { chapter, page in
            if chapter == 0, page == 2 { backChapterLanded.fulfill() }
        }
        sendSwipe(points: [(CGPoint(x: 10, y: 0), .zero), (CGPoint(x: 70, y: 0), .zero)])
        wait(for: [backChapterLanded], timeout: 5)
        XCTAssertEqual(container.currentChapterIndex, 0)
        XCTAssertEqual(container.currentPageIndex, 2)
    }

    func testReducedMotionBurstCountsEachGestureOnceAcrossCachedBoundary() {
        let container = makeContainer()
        container.systemReduceMotionOverride = true
        container.pageTurnAnimationEnabled = false
        XCTAssertEqual(container.pageTurnPanGesture?.isEnabled, true)
        let delegate = ChapterEdgeDelegate()
        container.pageDelegate = delegate
        let initial = expectation(description: "先落在第一章倒数第二页")
        delegate.onReport = { chapter, page in
            if chapter == 0 && page == 1 { initial.fulfill() }
        }
        container.setChapterPages(models: models(chapter: 0, count: 3), chapterIndex: 0,
                                  initialPageIndex: 1, animated: false)
        wait(for: [initial], timeout: 5)
        let nextPages = models(chapter: 1, count: 4)
        container.setAdjacentPages([1: nextPages])
        delegate.onNext = { XCTFail("已预排的相邻章不应发起额外请求") }
        delegate.onPrevious = { XCTFail("向前连翻不应请求上一章") }
        let landed = expectation(description: "三次滑动后落在第二章第二页")
        delegate.onReport = { chapter, page in
            if chapter == 1 && page == 1 { landed.fulfill() }
            if chapter > 1 || (chapter == 1 && page > 1) { XCTFail("连续翻页多走了一步") }
        }

        // 同一轮 RunLoop 投递，覆盖过渡期间的相对步数队列和重复结束事件。
        let pan = MockPageTurnPanGestureRecognizer()
        for _ in 0..<3 {
            pan.mockTranslation = CGPoint(x: -20, y: 0)
            pan.state = .began
            container.handlePageTurnPan(pan)
            pan.mockTranslation = CGPoint(x: -140, y: 0)
            pan.state = .ended
            container.handlePageTurnPan(pan)
            container.handlePageTurnPan(pan)
        }
        wait(for: [landed], timeout: 5)
        XCTAssertEqual(delegate.navigationStarts, 3)
        XCTAssertEqual(container.currentChapterIndex, 1)
        XCTAssertEqual(container.currentPageIndex, 1)
        XCTAssertEqual(container.currentVisiblePageVC?.pageModel, nextPages[1])
    }

    func testReducedMotionPanCancelAndSubThresholdEndFlushDeferredBoundaryRefresh() {
        func makeSinglePageReducedMotionContainer() -> MTSKReadPageContainer {
            let container = MTSKReadPageContainer.create(turnPageType: 1)
            container.systemReduceMotionOverride = true
            let delegate = ChapterEdgeDelegate()
            container.pageDelegate = delegate
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = container
            window.makeKeyAndVisible()
            container.view.layoutIfNeeded()
            self.window = window

            let landed = expectation(description: "single-page chapter landed")
            delegate.onReport = { chapter, page in
                if chapter == 0, page == 0 { landed.fulfill() }
            }
            container.setChapterPages(models: models(chapter: 0, count: 1), chapterIndex: 0, initialPageIndex: 0, animated: false)
            wait(for: [landed], timeout: 5)
            delegate.onReport = nil
            return container
        }

        // 取消手势时应冲刷延迟的下一章边界刷新
        let cancelContainer = makeSinglePageReducedMotionContainer()
        let cancelPan = MockPageTurnPanGestureRecognizer()
        cancelPan.mockTranslation = CGPoint(x: -10, y: 0)
        cancelPan.mockVelocity = .zero
        cancelPan.state = .began
        cancelContainer.handlePageTurnPan(cancelPan)
        cancelPan.mockTranslation = CGPoint(x: -30, y: 0)
        cancelPan.state = .changed
        cancelContainer.handlePageTurnPan(cancelPan)
        cancelContainer.setAdjacentPages([1: models(chapter: 1, count: 2)])
        XCTAssertTrue(cancelContainer.needsAdjacentBoundaryRefresh)

        cancelPan.state = .cancelled
        cancelContainer.handlePageTurnPan(cancelPan)
        let flushedCancel = expectation(description: "deferred boundary refresh flushed on cancel")
        DispatchQueue.main.async { flushedCancel.fulfill() }
        wait(for: [flushedCancel], timeout: 2)
        XCTAssertFalse(cancelContainer.needsAdjacentBoundaryRefresh)
        XCTAssertEqual(cancelContainer.currentChapterIndex, 0)
        XCTAssertEqual(cancelContainer.currentPageIndex, 0)

        // 未达阈值松手时应冲刷延迟的上一章边界刷新且不翻页
        let shortContainer = makeSinglePageReducedMotionContainer()
        let shortPan = MockPageTurnPanGestureRecognizer()
        shortPan.mockTranslation = CGPoint(x: -5, y: 0)
        shortPan.mockVelocity = .zero
        shortPan.state = .began
        shortContainer.handlePageTurnPan(shortPan)
        shortContainer.setAdjacentPages([-1: models(chapter: -1, count: 2)])
        XCTAssertTrue(shortContainer.needsAdjacentBoundaryRefresh)

        shortPan.mockTranslation = CGPoint(x: -10, y: 0)
        shortPan.state = .ended
        shortContainer.handlePageTurnPan(shortPan)
        let flushedSubThreshold = expectation(description: "deferred boundary refresh flushed on sub-threshold end")
        DispatchQueue.main.async { flushedSubThreshold.fulfill() }
        wait(for: [flushedSubThreshold], timeout: 2)
        XCTAssertFalse(shortContainer.needsAdjacentBoundaryRefresh)
        XCTAssertEqual(shortContainer.currentChapterIndex, 0)
        XCTAssertEqual(shortContainer.currentPageIndex, 0)
    }

    // MARK: - Batch 6 (6A / 6B)

    func testBoundaryPanCooldownCancelAndDynamicPrefetchArrival() {
        let container = makeContainer()
        let delegate = ChapterEdgeDelegate()
        container.pageDelegate = delegate

        let landed = expectation(description: "last page landed")
        delegate.onReport = { chapter, page in
            if chapter == 0, page == 2 { landed.fulfill() }
        }
        container.setChapterPages(models: models(chapter: 0, count: 3), chapterIndex: 0, initialPageIndex: 2, animated: false)
        wait(for: [landed], timeout: 5)
        delegate.onReport = nil

        let pan = MockPageTurnPanGestureRecognizer()
        var nextCount = 0
        delegate.onNext = { nextCount += 1 }
        delegate.onPrevious = { XCTFail("末页左滑不得请求上一章") }

        // 1. 末页 -32pt 触发一次下一章请求；0.8s 冷却期内的第二次结束不得重复触发。
        pan.mockTranslation = CGPoint(x: -32, y: 0)
        pan.state = .ended
        container.handleBoundaryPan(pan)
        container.handleBoundaryPan(pan)
        XCTAssertEqual(nextCount, 1)
        XCTAssertEqual(delegate.navigationStarts, 1)

        // 2. 拖动中预排到达并取消：刷新相邻页边界但不上报新页码、不发起章节请求。
        delegate.onReport = { _, _ in XCTFail("取消不得提交新页码") }
        pan.mockTranslation = CGPoint(x: -16, y: 0)
        pan.state = .began
        container.handleBoundaryPan(pan)
        container.setAdjacentPages([1: models(chapter: 1, count: 2)])
        XCTAssertTrue(container.needsAdjacentBoundaryRefresh)
        pan.state = .cancelled
        container.handleBoundaryPan(pan)
        let flushed = expectation(description: "boundary refresh flushed after cancel")
        DispatchQueue.main.async { flushed.fulfill() }
        wait(for: [flushed], timeout: 2)
        XCTAssertFalse(container.needsAdjacentBoundaryRefresh)
        XCTAssertEqual(nextCount, 1)
        XCTAssertEqual(container.currentChapterIndex, 0)
        XCTAssertEqual(container.currentPageIndex, 2)

        // 3. 下一章空数组 vs 非空数组与开始阶段判断保持既有差异语义。
        XCTAssertFalse(
            ReaderPageTurnPolicy.shouldBeginBoundaryPan(
                currentPage: 2,
                pageCount: 3,
                hasPreviousAdjacentEntry: false,
                hasNextAdjacentEntry: true
            )
        )
        XCTAssertEqual(
            ReaderPageTurnPolicy.boundaryChapterRequest(
                translation: CGPoint(x: -40, y: 0),
                isVerticalPaging: false,
                currentPage: 2,
                pageCount: 3,
                hasPreviousChapterPages: false,
                hasNextChapterPages: false
            ),
            .nextChapter
        )
        XCTAssertEqual(
            ReaderPageTurnPolicy.boundaryChapterRequest(
                translation: CGPoint(x: -40, y: 0),
                isVerticalPaging: false,
                currentPage: 2,
                pageCount: 3,
                hasPreviousChapterPages: false,
                hasNextChapterPages: true
            ),
            .none
        )
    }

    func testReducedMotionBurstThenSwipeBackPreservesPageOrderAndMotionCombinations() {
        let combinations: [(followSystem: Bool, animationEnabled: Bool, expectedSwipesAnimated: Bool, expectedTapAnimated: Bool)] = [
            (true, false, false, false),
            (true, true, false, false),
            (false, false, true, false),
        ]
        for combo in combinations {
            let policy = ReaderPageTurnPolicy.MotionPolicy(
                pageTurnAnimationEnabled: combo.animationEnabled,
                followsSystemReduceMotion: combo.followSystem,
                systemReduceMotionEnabled: true
            )
            XCTAssertEqual(policy.animatesSwipes, combo.expectedSwipesAnimated)
            XCTAssertEqual(policy.animatesTapAndProgrammatic, combo.expectedTapAnimated)
        }

        let container = makeContainer()
        container.systemReduceMotionOverride = true
        container.pageTurnAnimationEnabled = false
        let delegate = ChapterEdgeDelegate()
        container.pageDelegate = delegate
        let initial = expectation(description: "start at ch0 p1")
        delegate.onReport = { chapter, page in
            if chapter == 0, page == 1 { initial.fulfill() }
        }
        container.setChapterPages(models: models(chapter: 0, count: 3), chapterIndex: 0, initialPageIndex: 1, animated: false)
        wait(for: [initial], timeout: 5)

        let prevPages = models(chapter: 0, count: 3)
        let nextPages = models(chapter: 1, count: 4)
        container.setAdjacentPages([1: nextPages])
        delegate.onNext = { XCTFail("已缓存下一章不应发起额外请求") }
        delegate.onPrevious = { XCTFail("已缓存上一章不应发起额外请求") }

        let forwardLanded = expectation(description: "forward burst landed ch1 p1")
        delegate.onReport = { chapter, page in
            if chapter == 1, page == 1 { forwardLanded.fulfill() }
        }
        let pan = MockPageTurnPanGestureRecognizer()
        for _ in 0..<3 {
            pan.mockTranslation = CGPoint(x: -20, y: 0)
            pan.state = .began
            container.handlePageTurnPan(pan)
            pan.mockTranslation = CGPoint(x: -140, y: 0)
            pan.state = .ended
            container.handlePageTurnPan(pan)
        }
        wait(for: [forwardLanded], timeout: 5)
        XCTAssertEqual(container.currentVisiblePageVC?.pageModel, nextPages[1])

        // 回滑两步回到 ch0 p2，核对页序与文本。
        let backToFirst = expectation(description: "back to ch1 p0")
        delegate.onReport = { chapter, page in
            if chapter == 1, page == 0 { backToFirst.fulfill() }
        }
        pan.mockTranslation = CGPoint(x: 20, y: 0)
        pan.state = .began
        container.handlePageTurnPan(pan)
        pan.mockTranslation = CGPoint(x: 120, y: 0)
        pan.state = .ended
        container.handlePageTurnPan(pan)
        wait(for: [backToFirst], timeout: 5)
        XCTAssertEqual(container.currentVisiblePageVC?.pageModel, nextPages[0])

        let backToPrevChapter = expectation(description: "back to ch0 p2")
        delegate.onReport = { chapter, page in
            if chapter == 0, page == 2 { backToPrevChapter.fulfill() }
        }
        pan.mockTranslation = CGPoint(x: 20, y: 0)
        pan.state = .began
        container.handlePageTurnPan(pan)
        pan.mockTranslation = CGPoint(x: 120, y: 0)
        pan.state = .ended
        container.handlePageTurnPan(pan)
        wait(for: [backToPrevChapter], timeout: 5)
        XCTAssertEqual(container.currentChapterIndex, 0)
        XCTAssertEqual(container.currentPageIndex, 2)
        XCTAssertEqual(container.currentVisiblePageVC?.pageModel?.attributedString.string, prevPages[2].attributedString.string)
    }

    func testWatchdogTimeoutRecoversBusyStateAndClearsPaperAndLightWipeEffects() {
        for mode in [MTSKReadPageContainer.paperTurnPageType, MTSKReadPageContainer.lightWipeTurnPageType] {
            let container = MTSKReadPageContainer.create(turnPageType: mode)
            container.transitionWatchdogInterval = 0.05
            let delegate = ChapterEdgeDelegate()
            container.pageDelegate = delegate
            let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            window.rootViewController = container
            window.makeKeyAndVisible()
            container.view.layoutIfNeeded()
            self.window = window

            let initial = expectation(description: "initial page landed for mode \(mode)")
            delegate.onReport = { chapter, page in
                if chapter == 0, page == 0 { initial.fulfill() }
            }
            container.setChapterPages(models: models(chapter: 0, count: 2), chapterIndex: 0, initialPageIndex: 0, animated: false)
            wait(for: [initial], timeout: 5)

            var unexpectedReport = false
            delegate.onReport = { _, _ in unexpectedReport = true }

            let scrollView = container.view.subviews.compactMap { $0 as? UIScrollView }.first
            let syntheticPage = UIView(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
            syntheticPage.transform = CGAffineTransform(translationX: -120, y: 0)
            syntheticPage.layer.zPosition = 2
            syntheticPage.layer.shadowOpacity = 0.3
            syntheticPage.layer.opacity = 0.5
            scrollView?.addSubview(syntheticPage)

            container.pageViewController(container, willTransitionTo: [])
            let watchdogDone = expectation(description: "watchdog fired for mode \(mode)")
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { watchdogDone.fulfill() }
            wait(for: [watchdogDone], timeout: 2)

            XCTAssertFalse(unexpectedReport, "未换页时看门狗恢复不应重复上报位置")
            XCTAssertEqual(syntheticPage.transform, .identity)
            XCTAssertEqual(syntheticPage.layer.zPosition, 0)
            if mode == MTSKReadPageContainer.paperTurnPageType {
                XCTAssertEqual(syntheticPage.layer.shadowOpacity, 0)
                XCTAssertNil(syntheticPage.layer.shadowPath)
            } else {
                XCTAssertEqual(syntheticPage.layer.opacity, 1)
                XCTAssertNil(syntheticPage.layer.mask)
            }

            // 恢复后队列应可正常处理下一次翻页。
            let nextLanded = expectation(description: "next page works after watchdog for mode \(mode)")
            delegate.onReport = { chapter, page in
                if chapter == 0, page == 1 { nextLanded.fulfill() }
            }
            container.gotoNextPage(animated: false)
            wait(for: [nextLanded], timeout: 5)
        }
    }

    func testDoubleColumnToSingleColumnClearsRightColumnTextOnReuse() {
        let container = makeContainer()
        let delegate = ChapterEdgeDelegate()
        container.pageDelegate = delegate

        let spreadModel = MTSKPageViewModel(
            chapterIndex: 0,
            chapterTitle: "第1章",
            pageIndex: 0,
            totalPages: 2,
            attributedString: NSAttributedString(string: "left column body"),
            secondaryAttributedString: NSAttributedString(string: "right column stale body"),
            isDoubleColumnSpread: true
        )
        let singleModel = MTSKPageViewModel(
            chapterIndex: 0,
            chapterTitle: "第1章",
            pageIndex: 1,
            totalPages: 2,
            attributedString: NSAttributedString(string: "single column body"),
            secondaryAttributedString: nil,
            isDoubleColumnSpread: false
        )

        let spreadLanded = expectation(description: "spread page landed")
        delegate.onReport = { chapter, page in
            if chapter == 0, page == 0 { spreadLanded.fulfill() }
        }
        container.setChapterPages(models: [spreadModel, singleModel], chapterIndex: 0, initialPageIndex: 0, animated: false)
        wait(for: [spreadLanded], timeout: 5)
        XCTAssertEqual(container.currentVisiblePageVC?.textViewL.attributedString?.string, "left column body")
        XCTAssertEqual(container.currentVisiblePageVC?.textViewR.attributedString?.string, "right column stale body")

        let singleLanded = expectation(description: "single page landed")
        delegate.onReport = { chapter, page in
            if chapter == 0, page == 1 { singleLanded.fulfill() }
        }
        container.gotoPage(at: 1, animated: false)
        wait(for: [singleLanded], timeout: 5)
        XCTAssertEqual(container.currentVisiblePageVC?.textViewL.attributedString?.string, "single column body")
        XCTAssertNil(container.currentVisiblePageVC?.textViewR.attributedString)
    }

    func testLightWipePinsSingleContentPageWithoutJitter() {
        let width: CGFloat = 390
        let height: CGFloat = 844
        let scrollView = UIScrollView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        scrollView.contentSize = CGSize(width: width * 3, height: height)

        let leftPage = UIView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        let leftBody = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        leftPage.addSubview(leftBody)
        let emptyRightSlot = UIView(frame: CGRect(x: width, y: 0, width: width, height: height))
        scrollView.addSubview(leftPage)
        scrollView.addSubview(emptyRightSlot)

        let coordinator = MTSKLightWipeLayerCoordinator()
        func assertBeamHiddenAndBodyVisible(on page: UIView, body: UIView, file: StaticString = #filePath, line: UInt = #line) {
            if let beam = coordinator.beamLayer(on: page) {
                XCTAssertEqual(beam.name, MTSKLightWipeLayerCoordinator.beamLayerName, file: file, line: line)
                XCTAssertTrue(beam.isHidden && beam.opacity == 0, file: file, line: line)
            }
            XCTAssertFalse(body.isHidden, file: file, line: line)
            XCTAssertFalse(body.layer.isHidden, file: file, line: line)
            XCTAssertEqual(body.layer.opacity, 1, file: file, line: line)
        }

        // 先建立静止态记录
        scrollView.contentOffset = .zero
        coordinator.apply(
            in: scrollView,
            backgroundLuminance: 0.85,
            currentVisibleVCView: leftPage,
            reduceMotion: false
        )
        XCTAssertTrue(coordinator.restingPageView === leftPage)
        XCTAssertEqual(coordinator.lastRestingOriginX, 0)

        // 前翻首帧：仅左页有内容、右槽为空，左页须锚定在屏幕 x = 0 且无遮罩/光带，正文保持可见，不覆盖静止态
        scrollView.contentOffset = CGPoint(x: 24, y: 0)
        coordinator.apply(
            in: scrollView,
            backgroundLuminance: 0.85,
            currentVisibleVCView: leftPage,
            reduceMotion: false
        )
        let leftPosition1 = (leftPage.center.x - leftPage.bounds.width / 2 - scrollView.contentOffset.x) / width
        XCTAssertEqual(leftPage.transform.tx, -leftPosition1 * width, accuracy: 0.001)
        XCTAssertEqual(leftPosition1 * width + leftPage.transform.tx, 0, accuracy: 0.001)
        XCTAssertNil(leftPage.layer.mask)
        XCTAssertEqual(leftPage.layer.zPosition, 0)
        XCTAssertEqual(leftPage.layer.opacity, 1)
        assertBeamHiddenAndBodyVisible(on: leftPage, body: leftBody)
        XCTAssertTrue(coordinator.restingPageView === leftPage)
        XCTAssertEqual(coordinator.lastRestingOriginX, 0)

        // 双页就绪后过渡到双页合成，迁出页屏幕坐标仍恒为 0，且双页光带层均已激活
        let incomingBody = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        emptyRightSlot.addSubview(incomingBody)
        scrollView.contentOffset = CGPoint(x: 60, y: 0)
        coordinator.apply(
            in: scrollView,
            backgroundLuminance: 0.85,
            currentVisibleVCView: leftPage,
            reduceMotion: false
        )
        let leftPosition2 = (leftPage.center.x - leftPage.bounds.width / 2 - scrollView.contentOffset.x) / width
        XCTAssertEqual(leftPosition2 * width + leftPage.transform.tx, 0, accuracy: 0.001)
        XCTAssertNotNil(emptyRightSlot.layer.mask)
        XCTAssertNotNil(coordinator.beamLayer(on: leftPage))
        XCTAssertFalse(coordinator.beamLayer(on: leftPage)?.isHidden ?? true)
        XCTAssertNotNil(coordinator.beamLayer(on: emptyRightSlot))
        XCTAssertFalse(coordinator.beamLayer(on: emptyRightSlot)?.isHidden ?? true)

        // 回到静止态后复位：光带隐藏，正文子视图仍保持可见
        scrollView.contentOffset = CGPoint(x: width, y: 0)
        coordinator.apply(
            in: scrollView,
            backgroundLuminance: 0.85,
            currentVisibleVCView: emptyRightSlot,
            reduceMotion: false
        )
        XCTAssertEqual(leftPage.transform, .identity)
        XCTAssertEqual(emptyRightSlot.transform, .identity)
        XCTAssertNil(emptyRightSlot.layer.mask)
        assertBeamHiddenAndBodyVisible(on: leftPage, body: leftBody)
        assertBeamHiddenAndBodyVisible(on: emptyRightSlot, body: incomingBody)
        XCTAssertTrue(coordinator.restingPageView === emptyRightSlot)
        XCTAssertEqual(coordinator.lastRestingOriginX, width)

        // 后翻首帧：仅右页有内容、左槽为空，右页须锚定在屏幕 x = 0，光带隐藏而正文可见
        let emptyLeftSlot = UIView(frame: CGRect(x: 0, y: 0, width: width, height: height))
        let rightPage = UIView(frame: CGRect(x: width, y: 0, width: width, height: height))
        let rightBody = UIView(frame: CGRect(x: 0, y: 0, width: 10, height: 10))
        rightPage.addSubview(rightBody)
        scrollView.subviews.forEach { $0.removeFromSuperview() }
        scrollView.addSubview(emptyLeftSlot)
        scrollView.addSubview(rightPage)
        scrollView.contentOffset = CGPoint(x: width - 24, y: 0)
        coordinator.apply(
            in: scrollView,
            backgroundLuminance: 0.85,
            currentVisibleVCView: rightPage,
            reduceMotion: false
        )
        let rightPosition = (rightPage.center.x - rightPage.bounds.width / 2 - scrollView.contentOffset.x) / width
        XCTAssertEqual(rightPage.transform.tx, -rightPosition * width, accuracy: 0.001)
        XCTAssertEqual(rightPosition * width + rightPage.transform.tx, 0, accuracy: 0.001)
        XCTAssertNil(rightPage.layer.mask)
        assertBeamHiddenAndBodyVisible(on: rightPage, body: rightBody)

        // Reduce Motion 下单页偏移仍保持 transform == .identity
        coordinator.apply(
            in: scrollView,
            backgroundLuminance: 0.85,
            currentVisibleVCView: rightPage,
            reduceMotion: true
        )
        XCTAssertEqual(rightPage.transform, .identity)
        XCTAssertNil(rightPage.layer.mask)
    }

    // MARK: - Helpers

    private func makeContainer() -> MTSKReadPageContainer {
        let container = MTSKReadPageContainer.create(turnPageType: 0)
        container.pageTurnAnimationEnabled = true
        let frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        let window: UIWindow
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = frame
        } else {
            window = UIWindow(frame: frame)
        }
        window.rootViewController = container
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
        container.view.layoutIfNeeded()
        self.window = window
        return container
    }

    private func makeSecondToLastPage() -> (MTSKReadPageContainer, ChapterEdgeDelegate) {
        let container = makeContainer()
        let delegate = ChapterEdgeDelegate()
        container.pageDelegate = delegate
        let landed = expectation(description: "initial second-to-last page landed")
        delegate.onReport = { chapter, page in
            if chapter == 0, page == 1 { landed.fulfill() }
        }
        container.setChapterPages(
            models: models(chapter: 0, count: 3), chapterIndex: 0,
            initialPageIndex: 1, animated: false
        )
        wait(for: [landed], timeout: 5)
        delegate.onReport = nil
        return (container, delegate)
    }

    private func tripleTapAndWaitForChapter(
        _ container: MTSKReadPageContainer,
        _ delegate: ChapterEdgeDelegate,
        _ onRequest: @escaping (MTSKReadPageContainer, ReaderPageTurnPolicy.SlideChapterLoad.Request) -> Void
    ) {
        let requested = expectation(description: "next chapter requested")
        delegate.onNext = { [weak container] in
            guard let container, let request = container.slideLoad.pending else { return }
            onRequest(container, request)
            requested.fulfill()
        }
        // 同一轮 RunLoop 连续触发，全部发生在首段动画结束之前。
        container.turnByTap(1)
        container.turnByTap(1)
        container.turnByTap(1)
        wait(for: [requested], timeout: 5)
    }

    private func models(chapter: Int, count: Int) -> [MTSKPageViewModel] {
        (0..<count).map { page in
            MTSKPageViewModel(
                chapterIndex: chapter,
                chapterTitle: "第\(chapter + 1)章",
                pageIndex: page,
                totalPages: count,
                attributedString: NSAttributedString(string: "chapter \(chapter) page \(page)")
            )
        }
    }
}
