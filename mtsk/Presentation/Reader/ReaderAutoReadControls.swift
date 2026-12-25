import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct ReaderAutoReadControls: View {
    @ObservedObject var session: ReaderAutoReadSession
    let onStart: () -> Void

    var body: some View {
        if session.phase != .idle && !session.controlsCollapsed {
            HStack(spacing: 0) {
                switch session.phase {
                case .idle:
                    EmptyView()
                case .finished:
                    status("已读完")
                case .waitingForChapter:
                    ProgressView()
                        .controlSize(.small)
                        .padding(.leading, 12)
                    status("正在加载下一章")
                    control("暂停自动阅读", image: "pause.fill", id: "pause", action: session.pause)
                case .chapterFailed:
                    status("下一章加载失败")
                    control("重试下一章", image: "arrow.clockwise", id: "retry", action: onStart)
                case .running, .paused:
                    let paused = session.phase == .paused
                    control(paused ? "继续自动阅读" : "暂停自动阅读",
                            image: paused ? "play.fill" : "pause.fill",
                            id: paused ? "resume" : "pause",
                            action: paused ? onStart : session.pause)
                    control("减慢", image: "minus", id: "slower") {
                        session.adjustPace(by: -ReaderAutoReadPace.step)
                    }
                    .disabled(session.pace == ReaderAutoReadPace.range.lowerBound)
                    Text("\(session.pace)%")
                        .font(.footnote.monospacedDigit())
                        .accessibilityLabel("自适应速度")
                        .accessibilityValue("\(session.pace)%")
                        .accessibilityIdentifier("reader.autoRead.pace")
                    control("加快", image: "plus", id: "faster") {
                        session.adjustPace(by: ReaderAutoReadPace.step)
                    }
                    .disabled(session.pace == ReaderAutoReadPace.range.upperBound)
                }
                control("收起自动阅读控制栏", image: "chevron.down", id: "collapse", action: session.collapseControls)
                control("结束自动阅读", image: "xmark", id: "stop", action: session.end)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 4)
            .appGlass(in: Capsule())
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("reader.autoRead.controls")
        }
    }

    private func status(_ title: LocalizedStringKey) -> some View {
        Text(title)
            .font(.footnote)
            .padding(.leading, 10)
    }

    private func control(_ title: LocalizedStringKey, image: String, id: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: image)
                .font(.system(size: 15, weight: .semibold))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .accessibilityIdentifier("reader.autoRead.\(id)")
    }
}

/// 局部常亮状态记录：保留进入阅读页前的系统常亮值，并在离开时仅当未被其他页面接管修改才恢复。
struct ReaderIdleTimerState: Equatable {
    private(set) var previousValue: Bool?
    private(set) var lastWrittenValue: Bool?

    mutating func apply(keepScreenOn: Bool, isAdvancing: Bool, currentSystemValue: Bool) -> Bool {
        if previousValue == nil {
            previousValue = currentSystemValue
        }
        let target = ReaderAutoReadSession.shouldDisableIdleTimer(
            keepScreenOn: keepScreenOn,
            isAdvancing: isAdvancing
        )
        lastWrittenValue = target
        return target
    }

    mutating func restoreIfUnchanged(currentSystemValue: Bool) -> Bool? {
        let previous = previousValue
        let lastWritten = lastWrittenValue
        previousValue = nil
        lastWrittenValue = nil
        guard let previous, let lastWritten, currentSystemValue == lastWritten else {
            return nil
        }
        return previous
    }
}

private struct ReaderAutoReadLifecycleModifier: ViewModifier {
    @ObservedObject var session: ReaderAutoReadSession
    let keepScreenOn: Bool
    let turnPageType: Int
    let isSuspended: Bool
    @Environment(\.scenePhase) private var scenePhase
    @State private var idleTimerState = ReaderIdleTimerState()

    func body(content: Content) -> some View {
        content
            .onAppear {
                applyIdleTimer()
            }
            .onDisappear {
                guard !isSuspended else { return }
                #if canImport(UIKit)
                if let restored = idleTimerState.restoreIfUnchanged(
                    currentSystemValue: UIApplication.shared.isIdleTimerDisabled
                ) {
                    UIApplication.shared.isIdleTimerDisabled = restored
                }
                #endif
            }
            .onChangeCompat(of: keepScreenOn) { _ in
                applyIdleTimer()
            }
            .onChangeCompat(of: session.phase.isAdvancing) { _ in
                applyIdleTimer()
            }
            .onChangeCompat(of: turnPageType) { newType in
                session.readingModeChanged(to: newType)
            }
            .onChangeCompat(of: scenePhase) { phase in
                if phase != .active {
                    session.pause()
                }
            }
    }

    private func applyIdleTimer() {
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = idleTimerState.apply(
            keepScreenOn: keepScreenOn,
            isAdvancing: session.phase.isAdvancing,
            currentSystemValue: UIApplication.shared.isIdleTimerDisabled
        )
        #endif
    }
}

/// 只负责「常亮」的阅读器生命周期：漫画等没有自动阅读会话的阅读器复用同一份进入前状态记录与恢复规则。
private struct ReaderKeepScreenOnModifier: ViewModifier {
    let keepScreenOn: Bool
    @State private var idleTimerState = ReaderIdleTimerState()

    func body(content: Content) -> some View {
        content
            .onAppear { applyIdleTimer() }
            .onDisappear {
                #if canImport(UIKit)
                if let restored = idleTimerState.restoreIfUnchanged(
                    currentSystemValue: UIApplication.shared.isIdleTimerDisabled
                ) {
                    UIApplication.shared.isIdleTimerDisabled = restored
                }
                #endif
            }
            .onChangeCompat(of: keepScreenOn) { _ in applyIdleTimer() }
    }

    private func applyIdleTimer() {
        #if canImport(UIKit)
        UIApplication.shared.isIdleTimerDisabled = idleTimerState.apply(
            keepScreenOn: keepScreenOn,
            isAdvancing: false,
            currentSystemValue: UIApplication.shared.isIdleTimerDisabled
        )
        #endif
    }
}

/// 统一接线自动阅读共享生命周期（常亮及进入前状态恢复、翻页模式切换、失活暂停）。
/// `isSuspended` 为 true（例如弹出全屏排版编辑器触发底层 onDisappear）时不恢复常亮。
extension View {
    func readerAutoReadLifecycle(
        session: ReaderAutoReadSession,
        keepScreenOn: Bool,
        turnPageType: Int,
        isSuspended: Bool = false
    ) -> some View {
        modifier(
            ReaderAutoReadLifecycleModifier(
                session: session,
                keepScreenOn: keepScreenOn,
                turnPageType: turnPageType,
                isSuspended: isSuspended
            )
        )
    }

    /// 没有自动阅读会话的阅读器只接线「常亮」偏好（共用同一份阅读器常亮状态与进入前恢复规则）。
    func readerKeepScreenOn(_ keepScreenOn: Bool) -> some View {
        modifier(ReaderKeepScreenOnModifier(keepScreenOn: keepScreenOn))
    }
}
