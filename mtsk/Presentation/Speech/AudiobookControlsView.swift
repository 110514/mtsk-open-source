//
//  AudiobookControlsView.swift
//  mtsk
//
//  Created by Claude on 2026/9/19.
//  2026-10-29 重设计：句级跳转 + 可拖动章节进度 + 形变播放键 + 次级工具行。
//

import SwiftUI

/// 时间格式化辅助函数：小于 1 小时为 mm:ss，大于等于 1 小时为 h:mm:ss
func formatAudiobookTime(_ seconds: TimeInterval) -> String {
    guard !seconds.isNaN, !seconds.isInfinite, seconds > 0 else { return "00:00" }
    let totalSec = Int(round(seconds))
    let hours = totalSec / 3600
    let minutes = (totalSec % 3600) / 60
    let secs = totalSec % 60
    if hours > 0 {
        return String(format: "%d:%02d:%02d", hours, minutes, secs)
    } else {
        return String(format: "%02d:%02d", minutes, secs)
    }
}

// MARK: - 章节进度条

/// 细轨进度条（朗读与有声书共用）：拖动时轨道加粗、拇指放大、时间显示目标位置，
/// 松手才跳转（拖动中不反复重启合成或重新缓冲）。旁白上下滑一次跳 15 秒。
struct ListeningProgressBar: View {
    let position: TimeInterval
    let total: TimeInterval
    var isFinished = false
    /// 两端时间之间的说明文字，如「剩余约 3 分钟」。
    var centerText = ""
    let onSeek: (TimeInterval) -> Void
    let onStep: (TimeInterval) -> Void
    @State private var dragFraction: Double?

    private var liveFraction: Double {
        if isFinished { return 1 }
        guard total > 0 else { return 0 }
        return min(max(position / total, 0), 1)
    }

    var body: some View {
        let fraction = dragFraction ?? liveFraction
        let dragging = dragFraction != nil
        VStack(spacing: 8) {
            GeometryReader { geo in
                let width = geo.size.width
                ZStack(alignment: .leading) {
                    Capsule().fill(AudiobookTheme.progressTrack)
                        .frame(height: dragging ? 8 : 4)
                    Capsule().fill(AudiobookTheme.accent)
                        .frame(width: max(width * fraction, dragging ? 8 : 4), height: dragging ? 8 : 4)
                    Circle()
                        .fill(AudiobookTheme.accent)
                        .frame(width: dragging ? 20 : 11, height: dragging ? 20 : 11)
                        .shadow(color: AudiobookTheme.accent.opacity(0.4), radius: dragging ? 8 : 3)
                        .offset(x: min(max(width * fraction - (dragging ? 10 : 5.5), -2), width - (dragging ? 18 : 9)))
                }
                .frame(height: 24)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { value in
                            guard width > 0, total > 0 else { return }
                            if dragFraction == nil { AppHaptics.light() }
                            withAnimation(AppMotion.fast) {
                                dragFraction = min(max(value.location.x / width, 0), 1)
                            }
                        }
                        .onEnded { _ in
                            if let target = dragFraction, total > 0 {
                                onSeek(target * total)
                            }
                            withAnimation(AppMotion.spring) { dragFraction = nil }
                        }
                )
                .animation(AppMotion.fast, value: dragging)
            }
            .frame(height: 24)

            HStack {
                Text(formatAudiobookTime(fraction * total))
                    .appChromeFont(size: 11, weight: .medium, design: .monospaced)
                    .foregroundStyle(dragging ? AudiobookTheme.accent : AudiobookTheme.secondaryText)
                Spacer()
                Text(centerText)
                    .appChromeFont(size: 11)
                    .foregroundStyle(AudiobookTheme.tertiaryText)
                Spacer()
                Text(formatAudiobookTime(total))
                    .appChromeFont(size: 11, weight: .medium, design: .monospaced)
                    .foregroundStyle(AudiobookTheme.secondaryText)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("本章进度")
        .accessibilityValue(centerText.isEmpty
            ? "\(Int(round(liveFraction * 100)))%"
            : "\(Int(round(liveFraction * 100)))%，\(centerText)")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onStep(15)
            case .decrement: onStep(-15)
            @unknown default: break
            }
        }
    }
}

/// 朗读的章节进度：位置、时长和剩余时间来自朗读会话。
struct ListeningScrubber: View {
    @ObservedObject var session: ReadAloudSessionStore

    var body: some View {
        ListeningProgressBar(
            position: session.chapterTimePosition,
            total: session.chapterTotalDuration,
            isFinished: session.phase == .ended,
            centerText: remainingText,
            onSeek: { session.seekToChapterTime($0) },
            onStep: { session.seek(by: $0) }
        )
    }

    private var remainingText: String {
        if session.phase == .ended {
            return "全书已播完"
        }
        guard let remaining = session.estimatedRemainingTime, remaining > 0 else {
            return ""
        }
        let minutes = Int(ceil(remaining / 60))
        return minutes <= 1 ? "剩余不到 1 分钟" : "剩余约 \(minutes) 分钟"
    }
}

// MARK: - 主控制

/// 上一章 · 上一句 · 播放 · 下一句 · 下一章。听文字时按句跳比按 15 秒跳更符合直觉。
struct ListeningTransport: View {
    @ObservedObject var session: ReadAloudSessionStore

    var body: some View {
        HStack(spacing: 0) {
            ListeningSideButton(symbol: "backward.end.fill", size: 17, label: "上一章") { session.previousChapter() }
                .disabled(!session.canGoPreviousChapter)
            ListeningSideButton(symbol: "backward.fill", size: 22, label: "上一句") { stepCue(-1) }
                .disabled(cueNeighbor(-1) == nil)
            ListeningPlayButton(
                isPlaying: session.isPlaying,
                isBusy: isBusy,
                isFailed: session.phase.isFailed,
                accessibilityIdentifier: "speech.player.toggle"
            ) {
                if session.phase.isFailed {
                    session.retryLastFailure()
                } else {
                    session.togglePlayPause()
                }
            }
            .disabled(session.phase == .idle && session.segments.isEmpty)
            .frame(maxWidth: .infinity)
            ListeningSideButton(symbol: "forward.fill", size: 22, label: "下一句") { stepCue(1) }
                .disabled(cueNeighbor(1) == nil)
            ListeningSideButton(symbol: "forward.end.fill", size: 17, label: "下一章") { session.nextChapter() }
                .disabled(!session.canGoNextChapter)
        }
        .frame(height: 84)
    }

    private var isBusy: Bool {
        session.phase == .preparing || session.phase == .transitioningChapter
    }

    private func cueNeighbor(_ step: Int) -> SpeechCue? {
        let cues = session.segments.flatMap(\.cues)
        guard let id = session.currentCue?.id, let index = cues.firstIndex(where: { $0.id == id }) else {
            return step > 0 ? cues.first : nil
        }
        let target = index + step
        return cues.indices.contains(target) ? cues[target] : nil
    }

    private func stepCue(_ step: Int) {
        if let cue = cueNeighbor(step) { session.seekToCue(cue) }
    }
}

// MARK: - 共用按钮

/// 大号播放键（朗读与有声书共用）：播放 / 暂停 / 失败重试三种字形，加载中外圈转动。
struct ListeningPlayButton: View {
    let isPlaying: Bool
    let isBusy: Bool
    let isFailed: Bool
    let accessibilityIdentifier: String
    let action: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var spin = false

    var body: some View {
        Button {
            AppHaptics.selection()
            action()
        } label: {
            ZStack {
                Circle()
                    .fill(AudiobookTheme.accent)
                    .frame(width: 74, height: 74)
                    .shadow(color: AudiobookTheme.accent.opacity(isPlaying ? 0.45 : 0.25),
                            radius: isPlaying ? 16 : 8, y: 6)
                    .scaleEffect(isPlaying ? 1 : 0.94)
                glyph
                    .font(.system(size: 28, weight: .bold))
                    .foregroundStyle(AudiobookTheme.accentButtonForeground)
                if isBusy {
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(AudiobookTheme.accent, style: StrokeStyle(lineWidth: 3, lineCap: .round))
                        .frame(width: 88, height: 88)
                        .rotationEffect(.degrees(spin ? 360 : 0))
                        .onAppear {
                            guard !reduceMotion else { return }
                            withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) { spin = true }
                        }
                        .onDisappear { spin = false }
                }
            }
            .frame(width: 92, height: 92)
            .animation(AppMotion.spring, value: isPlaying)
        }
        .buttonStyle(AppPressableButtonStyle())
        .accessibilityLabel(accessibilityTitle)
        .accessibilityIdentifier(accessibilityIdentifier)
    }

    @ViewBuilder
    private var glyph: some View {
        if isFailed {
            Image(systemName: "arrow.clockwise").transition(.scale.combined(with: .opacity))
        } else if isPlaying {
            Image(systemName: "pause.fill").transition(.scale(scale: 0.4).combined(with: .opacity))
        } else {
            Image(systemName: "play.fill").offset(x: 2).transition(.scale(scale: 0.4).combined(with: .opacity))
        }
    }

    private var accessibilityTitle: String {
        if isFailed { return "重试" }
        if isBusy { return "正在加载" }
        return isPlaying ? "暂停" : "播放"
    }
}

/// 播放键两侧的按钮。不可用时变淡，一眼看出已到第一句 / 最后一章。
struct ListeningSideButton: View {
    let symbol: String
    let size: CGFloat
    let label: String
    let action: () -> Void
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button {
            AppHaptics.light()
            action()
        } label: {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundStyle(AudiobookTheme.controlForeground.opacity(isEnabled ? 1 : 0.3))
                .frame(maxWidth: .infinity)
                .frame(height: 56)
                .contentShape(Rectangle())
        }
        .buttonStyle(AppPressableButtonStyle())
        .accessibilityLabel(label)
    }
}

/// 次级工具行的一格：图标或文字徽标在上，说明在下；启用中的功能用强调色。
struct ListeningToolbarItem: View {
    var symbol: String?
    var badge: String?
    let title: String
    var active = false

    var body: some View {
        VStack(spacing: 4) {
            Group {
                if let symbol {
                    Image(systemName: symbol).font(.system(size: 17, weight: .medium))
                } else if let badge {
                    Text(badge).appChromeFont(size: 14, weight: .bold, design: .rounded)
                }
            }
            .frame(height: 20)
            Text(title)
                .appChromeFont(size: 11, weight: .medium, design: title.contains(":") ? .monospaced : .default)
                .lineLimit(1)
        }
        .foregroundStyle(active ? AudiobookTheme.accent : AudiobookTheme.secondaryControlForeground)
        .frame(maxWidth: .infinity)
        .appControlTarget()
    }
}

// MARK: - 次级工具行

struct ListeningToolbar: View {
    @ObservedObject var session: ReadAloudSessionStore
    let onShowTimer: () -> Void
    let onShowDirectory: () -> Void
    let onShowSettings: () -> Void

    /// 朗读与有声书共用 `ListeningSpeed` 的 7 档（以前朗读少一档 0.5×）。
    static var speeds: [Double] { ListeningSpeed.presets }

    var body: some View {
        HStack(spacing: 0) {
            Menu {
                ForEach(Self.speeds, id: \.self) { rate in
                    Toggle(isOn: .radio(isOn: ListeningSpeed.matches(Double(session.playbackRate), rate)) {
                        session.setPlaybackRate(Float(rate))
                    }) {
                        Text(Self.speedTitle(rate))
                    }
                }
            } label: {
                ListeningToolbarItem(badge: Self.speedTitle(Double(session.playbackRate)), title: "语速",
                                     active: abs(session.playbackRate - 1) > 0.05)
            }
            .accessibilityLabel("播放速度 \(Self.speedTitle(Double(session.playbackRate)))")

            button(symbol: "moon.zzz", title: timerTitle, active: session.sleepTimerOption != .off, action: onShowTimer)
                .accessibilityLabel("定时关闭")
            button(symbol: "list.bullet", title: "目录", active: false, action: onShowDirectory)
                .accessibilityLabel("章节目录")
            button(symbol: "slider.horizontal.3", title: "设置", active: false, action: onShowSettings)
                .accessibilityLabel("朗读设置")
        }
        .frame(height: 50)
    }

    static func speedTitle(_ rate: Double) -> String {
        ListeningSpeed.title(rate)
    }

    private var timerTitle: String {
        Self.timerTitle(session.sleepTimerOption, remaining: session.sleepTimerRemainingSeconds)
    }

    /// 工具行上的定时文字：倒计时显示剩余分秒，其余显示当前选项。朗读与有声书共用。
    static func timerTitle(_ option: ReadAloudSleepTimerOption, remaining: Int?) -> String {
        switch option {
        case .off: return "定时"
        case .minutes15, .minutes30, .minutes60:
            if let remaining {
                return String(format: "%d:%02d", remaining / 60, remaining % 60)
            }
            return "定时中"
        case .endOfSegment: return "本句后"
        case .endOfChapter: return "本章后"
        }
    }

    private func button(symbol: String, title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.light()
            action()
        } label: {
            ListeningToolbarItem(symbol: symbol, title: title, active: active)
        }
        .buttonStyle(.plain)
    }
}

// MARK: - 章节目录

struct AudiobookChapterDirectorySheet: View {
    @ObservedObject var session: ReadAloudSessionStore
    @Binding var isPresented: Bool

    var body: some View {

        CompatibleNavigationRoot {
            Group {
                if session.availableChapterList.isEmpty {
                    VStack(spacing: AppSpacing.compact) {
                        Image(systemName: "list.bullet.rectangle")
                            .font(.system(size: 40))
                            .foregroundStyle(AudiobookTheme.secondaryText.opacity(0.6))
                        Text("暂无可用章节目录")
                            .appChromeFont(size: 15)
                            .foregroundStyle(AudiobookTheme.secondaryText)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollViewReader { proxy in
                        List {
                            ForEach(Array(session.availableChapterList.enumerated()), id: \.element.index) { displayIndex, item in
                                let isCurrent = (item.index == session.currentChapterIndex)
                                Button {
                                    AppHaptics.light()
                                    session.jumpToChapter(index: item.index)
                                    isPresented = false
                                } label: {
                                    HStack(spacing: AppSpacing.compact) {
                                        if isCurrent {
                                            RoundedRectangle(cornerRadius: 1.5)
                                                .fill(AudiobookTheme.accent)
                                                .frame(width: 3, height: 22)
                                        } else {
                                            Color.clear.frame(width: 3, height: 22)
                                        }

                                        Text(String(format: "%02d", displayIndex + 1))
                                            .appChromeFont(size: 13, weight: .medium, design: .monospaced)
                                            .foregroundStyle(isCurrent ? AudiobookTheme.accent : AudiobookTheme.tertiaryText)
                                            .frame(width: 24, alignment: .leading)

                                        VStack(alignment: .leading, spacing: 2) {
                                            Text(item.title)
                                                .appChromeFont(size: 15, weight: isCurrent ? .semibold : .regular)
                                                .foregroundStyle(AudiobookTheme.primaryText)
                                                .lineLimit(1)
                                            if isCurrent {
                                                Text("正在播放")
                                                    .appChromeFont(size: 11)
                                                    .foregroundStyle(AudiobookTheme.accent)
                                            }
                                        }

                                        Spacer()

                                        if isCurrent {
                                            Image(systemName: "speaker.wave.2.fill")
                                                .font(.system(size: 14))
                                                .foregroundStyle(AudiobookTheme.accent)
                                        }
                                    }
                                    .padding(.vertical, 9)
                                    .padding(.horizontal, 14)
                                    .contentShape(Rectangle())
                                    .background(
                                        RoundedRectangle(cornerRadius: 10)
                                            .fill(isCurrent ? AudiobookTheme.accent.opacity(0.10) : Color.clear)
                                    )
                                }
                                .buttonStyle(.plain)
                                .id(item.index)
                                .listRowInsets(EdgeInsets(top: AppSpacing.xSmall / 2, leading: AppSpacing.compact, bottom: AppSpacing.xSmall / 2, trailing: AppSpacing.compact))
                                .listRowSeparator(.hidden)
                                .listRowBackground(Color.clear)
                            }
                        }
                        .listStyle(.plain)
                        .appSettingsSurface()
                        .onAppear {
                            scrollToCurrentChapter(using: proxy)
                        }
                        .task(id: "\(session.availableChapterList.count)::\(session.currentChapterIndex)") {
                            scrollToCurrentChapter(using: proxy)
                            await Task.yield()
                            if !Task.isCancelled {
                                scrollToCurrentChapter(using: proxy)
                            }
                            try? await Task.sleep(nanoseconds: 120_000_000)
                            if !Task.isCancelled {
                                scrollToCurrentChapter(using: proxy)
                            }
                        }
                    }
                }
            }
            .navigationTitle("目录 (共 \(session.availableChapterList.count) 章)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("完成") {
                        isPresented = false
                    }
                }
            }
        }
    }

    private func scrollToCurrentChapter(using proxy: ScrollViewProxy) {
        let target = session.currentChapterIndex
        guard session.availableChapterList.contains(where: { $0.index == target }) else { return }
        proxy.scrollTo(target, anchor: .center)
    }
}
