import Foundation
import SwiftUI
import Testing
@testable import mtsk

@Suite("Reader panel transition state")
struct ReaderPanelTransitionStateTests {
    @Test @MainActor func progressRowRetractsWithLogicalPanelAndRestoresOnClose() {
        var state = ReaderPanelTransitionState<String>()
        let layout = ReaderBottomBarLayout()
        #expect(!state.retractsProgressRow)
        #expect(layout.panelAnchorHeight == ReadingChromeStyle.toolbarHeight)
        #expect(layout.height == layout.toolbarHeight + layout.progressHeight)

        for panel in ["settings", "fonts", "settings"] {
            state.applyOpen(panel)
            #expect(state.retractsProgressRow)
        }

        _ = state.applyClose()
        // 关闭即恢复展开，不等 rendered 卸载或固定延时清理。
        #expect(!state.retractsProgressRow)
        #expect(state.rendered == "settings")
        state.retireRendered()
        #expect(!state.retractsProgressRow)
        #expect(layout.height == layout.toolbarHeight + layout.progressHeight)
    }

    @Test func openSetsAllThreeStates() {
        var state = ReaderPanelTransitionState<String>()
        state.applyOpen("catalog")

        #expect(state.active == "catalog")
        #expect(state.rendered == "catalog")
        #expect(state.isVisible)
    }

    @Test func closeKeepsRenderedUntilTokenRetires() {
        var state = ReaderPanelTransitionState<String>()
        state.applyOpen("catalog")
        let token = state.applyClose()

        // 退场动画期间 rendered 必须还在（退出过渡要有对象可演）。
        #expect(state.active == nil)
        #expect(!state.isVisible)
        #expect(state.rendered == "catalog")
        #expect(state.shouldRetireRendered(token: token))

        state.retireRendered()
        #expect(state.rendered == nil)
    }

    @Test func reopenInvalidatesPendingRetire() {
        var state = ReaderPanelTransitionState<String>()
        state.applyOpen("settings")
        let token = state.applyClose()
        state.applyOpen("catalog")

        // 退场清理晚到时不能把刚重开的面板卸掉。
        #expect(!state.shouldRetireRendered(token: token))
        #expect(state.rendered == "catalog")
        #expect(state.isVisible)
    }

    @Test func closeAfterReopenRetiresWithNewToken() {
        var state = ReaderPanelTransitionState<String>()
        state.applyOpen("settings")
        _ = state.applyClose()
        state.applyOpen("catalog")
        let token = state.applyClose()

        #expect(state.shouldRetireRendered(token: token))
    }

    @Test func finishImmediatelyClearsEverything() {
        var state = ReaderPanelTransitionState<String>()
        state.applyOpen("catalog")
        let token = state.applyClose()
        state.finishImmediately()

        #expect(state.active == nil)
        #expect(state.rendered == nil)
        #expect(!state.isVisible)
        #expect(!state.shouldRetireRendered(token: token))
    }

    @Test func cleanupDelayShrinksWithReduceMotion() {
        #expect(ReaderPanelTransitionState<String>.cleanupDelayNanoseconds(reduceMotion: false) == 380_000_000)
        #expect(ReaderPanelTransitionState<String>.cleanupDelayNanoseconds(reduceMotion: true) == 140_000_000)
        #expect(ReaderPanelTransitionState<String>.cleanupDelayNanoseconds(reduceMotion: false)
            == ReaderPanelMotion.retirementDelayNanoseconds)
        #expect(ReaderPanelTransitionState<String>.cleanupDelayNanoseconds(reduceMotion: true)
            == ReaderPanelMotion.reducedRetirementDelayNanoseconds)
    }

    @Test func staleCloseTokenPreservesNewPanelAndNavigationPath() {
        var state = ReaderPanelTransitionState<String>()
        var navigation = ReaderPanelNavigation<String>()
        state.applyOpen("catalog")
        _ = navigation.open("catalog", asDetail: false)
        let closeToken = state.applyClose()

        state.applyOpen("settings")
        _ = navigation.open("settings", asDetail: false)
        _ = navigation.open("fonts", asDetail: true)

        let retired = state.retireIfMatching(token: closeToken, navigation: &navigation)
        #expect(!retired)
        #expect(state.active == "settings")
        #expect(state.rendered == "settings")
        #expect(state.isVisible)
        #expect(navigation.path == ["settings", "fonts"])
    }

    @Test func rapidReopenSamePanelPreservesStateAndPath() {
        var state = ReaderPanelTransitionState<String>()
        var navigation = ReaderPanelNavigation<String>()
        state.applyOpen("settings")
        _ = navigation.open("settings", asDetail: false)
        let oldToken = state.applyClose()

        state.applyOpen("settings")
        _ = navigation.open("fonts", asDetail: true)

        #expect(!state.retireIfMatching(token: oldToken, navigation: &navigation))
        #expect(state.active == "settings")
        #expect(state.rendered == "settings")
        #expect(state.isVisible)
        #expect(navigation.path == ["settings", "fonts"])
    }

    @Test func finishImmediatelyClearsNavigationAndInvalidatesPriorClose() {
        var state = ReaderPanelTransitionState<String>()
        var navigation = ReaderPanelNavigation<String>()
        state.applyOpen("catalog")
        _ = navigation.open("catalog", asDetail: false)
        let priorToken = state.applyClose()

        state.finishImmediately(clearing: &navigation)
        #expect(state.active == nil)
        #expect(state.rendered == nil)
        #expect(!state.isVisible)
        #expect(navigation.path.isEmpty)
        #expect(!state.shouldRetireRendered(token: priorToken))

        state.applyOpen("catalog")
        _ = navigation.open("catalog", asDetail: false)
        #expect(!state.retireIfMatching(token: priorToken, navigation: &navigation))
        #expect(state.rendered == "catalog")
        #expect(navigation.path == ["catalog"])
    }

    @Test func retireWithEmptyNavigationPathSucceeds() {
        var state = ReaderPanelTransitionState<String>()
        var navigation = ReaderPanelNavigation<String>()
        state.applyOpen("paging")
        let token = state.applyClose()

        #expect(state.retireIfMatching(token: token, navigation: &navigation))
        #expect(state.rendered == nil)
        #expect(navigation.path.isEmpty)
    }

    @Test @MainActor func scheduleRetirementChecksLiveBindingsAndRespectsCancellation() async {
        // 1. A 关闭后打开 B（含父子导航），A 的延迟清理必须完整保留 B 与路径。
        var staleState = ReaderPanelTransitionState<String>()
        var staleNav = ReaderPanelNavigation<String>()
        staleState.applyOpen("catalog")
        _ = staleNav.open("catalog", asDetail: false)
        let staleToken = staleState.applyClose()
        staleState.applyOpen("settings")
        _ = staleNav.open("settings", asDetail: false)
        _ = staleNav.open("fonts", asDetail: true)

        let staleTask = ReaderPanelTransitionState.scheduleRetirement(
            token: staleToken,
            reduceMotion: true,
            state: Binding(get: { staleState }, set: { staleState = $0 }),
            navigation: Binding(get: { staleNav }, set: { staleNav = $0 })
        )
        await staleTask.value
        #expect(staleState.active == "settings")
        #expect(staleState.rendered == "settings")
        #expect(staleState.isVisible)
        #expect(staleNav.path == ["settings", "fonts"])

        // 2. 有效令牌在 reduceMotion 下到期后应卸载 rendered 并清空路径。
        var validState = ReaderPanelTransitionState<String>()
        var validNav = ReaderPanelNavigation<String>()
        validState.applyOpen("catalog")
        _ = validNav.open("catalog", asDetail: false)
        let validToken = validState.applyClose()

        let validTask = ReaderPanelTransitionState.scheduleRetirement(
            token: validToken,
            reduceMotion: true,
            state: Binding(get: { validState }, set: { validState = $0 }),
            navigation: Binding(get: { validNav }, set: { validNav = $0 })
        )
        await validTask.value
        #expect(validState.rendered == nil)
        #expect(validNav.path.isEmpty)

        // 3. 任务被取消时不得提前卸载或清空导航。
        var cancelledState = ReaderPanelTransitionState<String>()
        var cancelledNav = ReaderPanelNavigation<String>()
        cancelledState.applyOpen("catalog")
        _ = cancelledNav.open("catalog", asDetail: false)
        let cancelledToken = cancelledState.applyClose()

        let cancelledTask = ReaderPanelTransitionState.scheduleRetirement(
            token: cancelledToken,
            reduceMotion: false,
            state: Binding(get: { cancelledState }, set: { cancelledState = $0 }),
            navigation: Binding(get: { cancelledNav }, set: { cancelledNav = $0 })
        )
        cancelledTask.cancel()
        await cancelledTask.value
        #expect(cancelledState.rendered == "catalog")
        #expect(cancelledNav.path == ["catalog"])
    }

    @Test @MainActor func fullScreenCatalogRetirementCoversExitAndRespectsToken() async {
        let regularDelay = ReaderPanelTransitionState<String>.cleanupDelayNanoseconds(reduceMotion: false)
        let fullScreenDelay = ReaderPanelTransitionState<String>.cleanupDelayNanoseconds(reduceMotion: false, isFullScreen: true)
        #expect(regularDelay >= 220_000_000)
        // 全屏目录退场走 drawer（缓入缓出 0.25s）：卸载须晚于动画结束。
        #expect(fullScreenDelay >= 250_000_000)

        let reducedFullScreenDelay = ReaderPanelTransitionState<String>.cleanupDelayNanoseconds(reduceMotion: true, isFullScreen: true)
        #expect(reducedFullScreenDelay >= 120_000_000)

        var state = ReaderPanelTransitionState<String>()
        var nav = ReaderPanelNavigation<String>()
        _ = nav.open("catalog", asDetail: false)
        state.applyOpen("catalog")
        let token = state.applyClose()

        let retireTask = ReaderPanelTransitionState.scheduleRetirement(
            token: token,
            reduceMotion: true,
            isFullScreen: true,
            state: Binding(get: { state }, set: { state = $0 }),
            navigation: Binding(get: { nav }, set: { nav = $0 })
        )
        await retireTask.value
        #expect(state.rendered == nil)
        #expect(nav.path.isEmpty)

        // 延迟卸载期间重开面板：旧 token 不得覆盖新面板。
        var reopenedState = ReaderPanelTransitionState<String>()
        var reopenedNav = ReaderPanelNavigation<String>()
        _ = reopenedNav.open("catalog", asDetail: false)
        reopenedState.applyOpen("catalog")
        let staleToken = reopenedState.applyClose()
        let staleTask = ReaderPanelTransitionState.scheduleRetirement(
            token: staleToken,
            reduceMotion: true,
            isFullScreen: true,
            state: Binding(get: { reopenedState }, set: { reopenedState = $0 }),
            navigation: Binding(get: { reopenedNav }, set: { reopenedNav = $0 })
        )
        _ = reopenedNav.open("settings", asDetail: false)
        reopenedState.applyOpen("settings")
        await staleTask.value
        #expect(reopenedState.active == "settings")
        #expect(reopenedState.rendered == "settings")
        #expect(reopenedNav.path == ["settings"])
    }

    @Test func catalogSessionLocksDirectionUntilNextOpen() {
        var state = ReaderPanelTransitionState<String>()
        var nav = ReaderPanelNavigation<String>()
        var session = ReaderCatalogTransitionSession()

        let session1 = state.openCatalog("catalog", direction: .left, session: &session)
        _ = nav.open("catalog", asDetail: false)
        #expect(session.sessionID == session1)
        #expect(session.lockedDirection == .left)
        #expect(session.phase == .opening)
        let opened1 = session.completeOpen(sessionID: session1, endpoint: .end)
        #expect(opened1)
        #expect(session.phase == .presented)

        // 同一会话内交互和退场始终沿用已锁定方向 `.left`，直到下一次打开才采纳新配置。
        let beganInteractive1 = session.beginInteractiveDismiss(sessionID: session1)
        #expect(beganInteractive1)
        #expect(session.lockedDirection == .left)
        let cancelledInteractive1 = session.cancelInteractiveDismiss(sessionID: session1, endpoint: .start)
        #expect(cancelledInteractive1)
        #expect(session.lockedDirection == .left)

        let closeToken = state.beginCatalogExit(catalogPanel: "catalog", intent: .returnToCurrent, session: &session)
        #expect(closeToken != nil)
        #expect(session.lockedDirection == .left)
        let completed = state.completeCatalogExit(
            sessionID: session1,
            closeToken: closeToken!,
            endpoint: .end,
            session: &session,
            navigation: &nav
        )
        #expect(completed == .returnToCurrent)
        #expect(state.rendered == nil)
        #expect(session.phase == .idle)

        // 下一次打开才锁定新的退出方向 `.up`
        let session2 = state.openCatalog("catalog", direction: .up, session: &session)
        #expect(session2 == session1 + 1)
        #expect(session.lockedDirection == .up)
        #expect(session.phase == .opening)
    }

    @Test func catalogSingleIntentGuardPreventsDoubleDismissAndRapidDoubleTap() {
        var state = ReaderPanelTransitionState<String>()
        var session = ReaderCatalogTransitionSession()

        let sid = state.openCatalog("catalog", direction: .right, session: &session)
        let opened = session.completeOpen(sessionID: sid, endpoint: .end)
        #expect(opened)

        // 快速连点两章或点章后又点返回：只接受第一条有效意图
        let firstToken = state.beginCatalogExit(catalogPanel: "catalog", intent: .selectTarget, session: &session)
        #expect(firstToken != nil)
        #expect(state.active == nil)
        #expect(!state.isVisible)
        #expect(state.rendered == "catalog")
        #expect(session.activeExitIntent == .selectTarget)
        #expect(session.activeCloseToken == firstToken)

        let secondJumpToken = state.beginCatalogExit(catalogPanel: "catalog", intent: .selectTarget, session: &session)
        #expect(secondJumpToken == nil)
        let backToken = state.beginCatalogExit(catalogPanel: "catalog", intent: .returnToCurrent, session: &session)
        #expect(backToken == nil)
        #expect(session.activeExitIntent == .selectTarget)
        #expect(session.activeCloseToken == firstToken)
        // 已在退场中不允许再进入交互跟手态
        let interactiveAfterExit = session.beginInteractiveDismiss(sessionID: sid)
        #expect(!interactiveAfterExit)
    }

    @Test func catalogCompletionRequiresEndEndpointAndCancellationPreservesCatalog() {
        var state = ReaderPanelTransitionState<String>()
        var nav = ReaderPanelNavigation<String>()
        var session = ReaderCatalogTransitionSession()

        let sid = state.openCatalog("catalog", direction: .down, session: &session)
        _ = nav.open("catalog", asDetail: false)
        let opened = session.completeOpen(sessionID: sid, endpoint: .end)
        #expect(opened)

        // 交互拖一半回拉取消：保持目录挂载与导航状态，不卸载
        let beganInteractive = session.beginInteractiveDismiss(sessionID: sid)
        #expect(beganInteractive)
        #expect(session.isInteractiveDismissing)
        let rejectedEndCancel = session.cancelInteractiveDismiss(sessionID: sid, endpoint: .end)
        #expect(!rejectedEndCancel)
        let rejectedStaleCancel = session.cancelInteractiveDismiss(sessionID: sid + 1, endpoint: .start)
        #expect(!rejectedStaleCancel)
        let cancelledAtStart = session.cancelInteractiveDismiss(sessionID: sid, endpoint: .start)
        #expect(cancelledAtStart)
        #expect(session.phase == .presented)
        #expect(state.active == "catalog")
        #expect(state.rendered == "catalog")
        #expect(state.isVisible)
        #expect(nav.path == ["catalog"])

        // 进入退出后，终点为 .start 或 .current 绝不卸载目录
        let token = state.beginCatalogExit(catalogPanel: "catalog", intent: .returnToCurrent, session: &session)!
        let startExit = state.completeCatalogExit(sessionID: sid, closeToken: token, endpoint: .start, session: &session, navigation: &nav)
        let currentExit = state.completeCatalogExit(sessionID: sid, closeToken: token, endpoint: .current, session: &session, navigation: &nav)
        #expect(startExit == nil)
        #expect(currentExit == nil)
        #expect(state.rendered == "catalog")
        #expect(nav.path == ["catalog"])

        // 仅在终点为 .end 且会话/令牌完全匹配时卸载目录
        let finished = state.completeCatalogExit(sessionID: sid, closeToken: token, endpoint: .end, session: &session, navigation: &nav)
        #expect(finished == .returnToCurrent)
        #expect(state.rendered == nil)
        #expect(nav.path.isEmpty)
        #expect(session.phase == .idle)
    }

    @Test func catalogStaleSessionAndTokenCannotUnmountReopenedCatalogOrOtherPanel() {
        var state = ReaderPanelTransitionState<String>()
        var nav = ReaderPanelNavigation<String>()
        var session = ReaderCatalogTransitionSession()

        // 1. 关旧目录后在退场动画完成前立刻重开目录：旧回调绝不得卸载新目录
        let oldSessionID = state.openCatalog("catalog", direction: .right, session: &session)
        _ = nav.open("catalog", asDetail: false)
        let oldCloseToken = state.beginCatalogExit(catalogPanel: "catalog", intent: .returnToCurrent, session: &session)!

        let newSessionID = state.openCatalog("catalog", direction: .up, session: &session)
        _ = nav.open("catalog", asDetail: false)
        #expect(newSessionID != oldSessionID)

        let staleResult = state.completeCatalogExit(
            sessionID: oldSessionID,
            closeToken: oldCloseToken,
            endpoint: .end,
            session: &session,
            navigation: &nav
        )
        #expect(staleResult == nil)
        #expect(state.active == "catalog")
        #expect(state.rendered == "catalog")
        #expect(state.isVisible)
        #expect(session.lockedDirection == .up)
        #expect(nav.path == ["catalog"])

        // 2. 令牌不匹配时也不卸载
        let newCloseToken = state.beginCatalogExit(catalogPanel: "catalog", intent: .selectTarget, session: &session)!
        let mismatchedTokenResult = state.completeCatalogExit(
            sessionID: newSessionID,
            closeToken: oldCloseToken,
            endpoint: .end,
            session: &session,
            navigation: &nav
        )
        #expect(mismatchedTokenResult == nil)
        #expect(state.rendered == "catalog")

        // 3. 切到其他面板并失效目录会话后，旧目录回调不得影响新面板
        state.applyOpen("settings")
        _ = nav.open("settings", asDetail: false)
        session.invalidate()
        let invalidatedSessionResult = state.completeCatalogExit(
            sessionID: newSessionID,
            closeToken: newCloseToken,
            endpoint: .end,
            session: &session,
            navigation: &nav
        )
        #expect(invalidatedSessionResult == nil)
        #expect(state.active == "settings")
        #expect(state.rendered == "settings")
        #expect(nav.path == ["settings"])
    }
}
