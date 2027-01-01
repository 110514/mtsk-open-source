//
//  VideoPlayerView.swift
//  mtsk
//
//  视频源播放页。竖屏：顶部 16:9 画面 + 下方剧集信息与选集网格；竖屏短剧全屏：9:16 铺满 + 右侧操作栏；横屏：画面铺满，选集从右侧滑出。
//  画面手势：单击显隐控件，双击播放/暂停，左右拖动快进退，左半边上下调亮度、右半边上下调音量，长按临时倍速。
//  控件播放中 3.5 秒自动隐藏；全屏可锁定（只留锁按钮）。
//

import AVKit
import SwiftUI

struct VideoPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var container: DependencyContainer
    @ObservedObject var viewModel: VideoPlayerViewModel
    @StateObject private var surface = VideoSurfaceController()

    @State private var controlsVisible = true
    @State private var hideTask: Task<Void, Never>?
    @State private var isLocked = false
    @State private var showsEpisodeDrawer = false
    @State private var hud: HUD?
    @State private var scrubTime: TimeInterval?
    @State private var gestureBaseline: CGFloat = 0
    @State private var webRoute: VideoReaderRoute?
    @State private var bookshelfSaveError: String?
    @State private var authUnavailableMessage: String?
    @State private var didRequestExit = false
    @State private var isPortraitFullscreen = false
    /// 本窗口竖屏顶部安全区记忆：只由探针样本驱动，区分旋转过渡的临时 0 与已稳定的真实 0。
    @State private var portraitInsetMemory = WindowPortraitInsetMemory()
    /// 当前容器是否横屏：探针回调在 GeometryReader 之外，用它避免把横屏样本写进竖屏记忆。
    @State private var isLandscapeContainer = false
    /// 承载窗口的顶部安全区。初值取窗口口径兜底，窗口因隐藏状态栏报 0 时再补回本屏幕的
    /// 物理刘海高度（`ScreenCutoutTopInsetCache`），之后由 `WindowSafeAreaObserver`
    /// 在旋转 / 外接屏 / 分屏 / iPad 多窗口重排时回写。
    @State private var windowTopInset: CGFloat = max(
        ReaderViewportLayout.currentWindowSafeAreaInsets().top,
        ScreenCutoutTopInsetCache.keyScreenCutoutTop()
    )

    private enum HUD: Equatable {
        case seek(target: TimeInterval, delta: TimeInterval)
        case brightness(CGFloat)
        case volume(Float)
    }

    var body: some View {
        GeometryReader { proxy in
            let landscape = proxy.size.width > proxy.size.height
            let mode = VideoFullscreenPolicy.layoutMode(
                isLandscapeContainer: landscape,
                isPortraitFullscreen: isPortraitFullscreen
            )
            // 顶部只避让窗口安全区（刘海/灵动岛/状态栏），不读页面安全区：
            // 页面安全区在 iOS 26 带「保留但透明」的导航栏高度，补偿首帧未生效时偏大，
            // 被 max 记忆锁住后顶部多空一段；GeometryReader 忽略安全区后页面上报还可能变 0。
            // 窗口口径不受导航栏占位与旋转残留影响，阅读页已这么用。
            let windowTop = windowTopInset
            let topInset = VideoFullscreenPolicy.topSafeInset(
                mode: mode,
                reported: windowTop,
                rememberedPortrait: portraitInsetMemory.rememberedTop
            )
            // 一个布局里换尺寸，不分两个分支：播放画面（AVPlayerLayer 与画中画）旋转时不重建。
            // 竖屏非全屏画面落在安全区内（刘海、灵动岛之下），上方用黑色补满；全屏（横屏或竖屏全屏）铺满整屏。
            VStack(spacing: 0) {
                playerArea(mode: mode, containerWidth: proxy.size.width)
                    .frame(maxWidth: .infinity, maxHeight: mode.isFullscreen ? .infinity : nil)
                    .frame(height: mode.isFullscreen ? nil : proxy.size.width * 9 / 16)
                    .background(Color.black.ignoresSafeArea(edges: mode.isFullscreen ? .all : .top))
                if !mode.isFullscreen {
                    VideoEpisodePanel(viewModel: viewModel)
                }
            }
            // 横屏全屏退回竖屏后系统安全区可能仍是横屏旧值（顶部控件顶到状态栏），
            // 显式按记住的竖屏安全区留白，不只靠系统刷新；切后台重排才恢复即此因。
            // 只扣一次：内容高度扣掉顶部留白，padding 再补回，总高仍为容器高，底部边界不变。
            .frame(height: VideoFullscreenPolicy.contentHeight(containerHeight: proxy.size.height, topInset: topInset), alignment: .top)
            .padding(.top, topInset)
            // 竖屏记忆只认探针上报的本窗口样本：全局 keyWindow 兜底值（windowTopInset 初值）
            // 可能是别的窗口，不能拿它播种记忆，否则外接屏真实 top=0 时会被别的窗口的 59 锁住。
            .onAppear {
                isLandscapeContainer = landscape
            }
            .onChange(of: landscape) { isLandscape in
                isLandscapeContainer = isLandscape
                if isLandscape, isPortraitFullscreen {
                    isPortraitFullscreen = false
                }
                showsEpisodeDrawer = false
                isLocked = false
                revealControls()
            }
            .onChange(of: isPortraitFullscreen) { _ in
                showsEpisodeDrawer = false
                isLocked = false
                revealControls()
            }
        }
        // 忽略顶部安全区必须加在 GeometryReader 本身：加在内层时容器仍从安全区下方起排，
        // padding 再加一次顶部留白，竖屏顶部会空出双倍高度的白边（#137 回归）。
        .ignoresSafeArea(.container, edges: .top)
        // 本窗口探针：忽略安全区后这块背景与窗口等大，取到的就是窗口安全区。
        .background(
            WindowSafeAreaObserver { sample in
                if abs(sample.top - windowTopInset) > 0.5 { windowTopInset = sample.top }
                // 横屏样本不能写进竖屏记忆：否则旋转回竖屏的过渡期会按 0 留白，返回按钮压状态栏。
                // 但换窗口的重置要照常生效：横屏时切到外接屏 / 多窗口重排，旧窗口的 59 不能带进新窗口。
                portraitInsetMemory.record(sample, countsAsPortrait: !isLandscapeContainer)
            }
            .allowsHitTesting(false)
        )
        .background(Color(uiColor: .systemBackground))
        .statusBarHidden(true)
        .navigationBarBackButtonHidden(true)
        .hidesNavigationBarCompat()
        .hidesTabBarOnPush()
        .alert("加入书架失败", isPresented: Binding(
            get: { bookshelfSaveError != nil },
            set: { if !$0 { bookshelfSaveError = nil } }
        )) {
            Button("知道了", role: .cancel) { bookshelfSaveError = nil }
        } message: { Text(bookshelfSaveError ?? "请稍后重试。") }
        .alert("无法打开登录页", isPresented: Binding(
            get: { authUnavailableMessage != nil },
            set: { if !$0 { authUnavailableMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { authUnavailableMessage = nil }
        } message: { Text(authUnavailableMessage ?? "") }
        .task { await viewModel.start() }
        .onAppear { revealControls() }
        .onDisappear {
            hideTask?.cancel()
            isPortraitFullscreen = false
            viewModel.stop()
        }
        .onChange(of: viewModel.phase) { phase in
            if phase == .playing { scheduleAutoHide() } else if phase != .buffering { revealControls(autoHide: false) }
        }
        .sheet(item: $webRoute) { route in
            VideoReaderView(route: route)
                .appContainerEnvironment(container)
        }
        .pageLifecycleLog("VideoPlayerView") {
            "chapter=\(viewModel.currentChapter.url) phase=\(viewModel.phase)"
        }
    }

    private func toggleFullscreen(currentlyFullscreen: Bool, landscape: Bool) {
        let transition = VideoFullscreenPolicy.toggleAction(
            currentlyFullscreen: currentlyFullscreen,
            isLandscapeContainer: landscape,
            isPortraitFullscreen: isPortraitFullscreen,
            videoSize: viewModel.videoSize
        )
        isPortraitFullscreen = transition.nextPortraitFullscreen
        if let requestedLandscape = transition.requestedLandscape {
            AppOrientationLock.request(landscape: requestedLandscape)
        }
    }

    // MARK: - 画面

    private func playerArea(mode: VideoPlayerLayoutMode, containerWidth: CGFloat) -> some View {
        let fullscreen = mode.isFullscreen
        let landscape = mode.isLandscape
        return ZStack {
            Color.black
                .ignoresSafeArea(edges: fullscreen ? .all : [])
            VideoPlayerSurface(player: viewModel.player, controller: surface, onGesture: { handle($0, fullscreen: fullscreen) })
                .ignoresSafeArea(edges: fullscreen ? .all : [])

            if viewModel.isBoosting {
                boostBadge
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 16)
                    .transition(.opacity)
            }
            centerStatus
            if let hud { hudView(hud).transition(.opacity.combined(with: .scale(scale: 0.92))) }

            if isLocked {
                lockButton.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, landscape ? 16 : 20)
                    .opacity(controlsVisible ? 1 : 0)
            } else if controlsVisible {
                controls(mode: mode).transition(.opacity)
            }

            if fullscreen, showsEpisodeDrawer {
                episodeDrawer(width: VideoFullscreenPolicy.episodeDrawerWidth(for: mode, containerWidth: containerWidth))
                    .transition(.move(edge: .trailing))
            }
        }
        .animation(.easeInOut(duration: 0.22), value: controlsVisible)
        .animation(.easeInOut(duration: 0.18), value: hud)
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: showsEpisodeDrawer)
        .animation(.easeInOut(duration: 0.2), value: viewModel.isBoosting)
    }

    @ViewBuilder
    private var centerStatus: some View {
        if let message = viewModel.errorMessage {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 26))
                Text(message).font(.footnote).multilineTextAlignment(.center).lineLimit(4)
                HStack(spacing: 12) {
                    if viewModel.accessFailure?.kind == .authentication {
                        Button("登录后重试") { requestAuthLogin(reason: message) }
                            .buttonStyle(.borderedProminent)
                    }
                    Button("重试") { viewModel.retry() }
                        .buttonStyle(.borderedProminent)
                    if viewModel.webFallback != nil {
                        Button("网页播放") { openWeb() }
                            .buttonStyle(.bordered)
                    }
                }
                .tint(.white)
                .foregroundStyle(.black)
            }
            .foregroundStyle(.white)
            .padding(24)
            .frame(maxWidth: 360)
        } else if viewModel.isBusy, hud == nil {
            VStack(spacing: 10) {
                ProgressView().progressViewStyle(.circular).tint(.white).scaleEffect(1.3)
                if viewModel.phase == .resolving {
                    Text("正在获取播放地址…").font(.caption).foregroundStyle(.white.opacity(0.8))
                }
            }
            .allowsHitTesting(false)
        }
    }

    // MARK: - 控件

    private func controls(mode: VideoPlayerLayoutMode) -> some View {
        let fullscreen = mode.isFullscreen
        let landscape = mode.isLandscape
        let edge: CGFloat = landscape ? 16 : 12
        return ZStack {
            Color.clear
                .frame(height: fullscreen ? 110 : 76)
                .background(
                    LinearGradient(colors: [.black.opacity(0.6), .clear], startPoint: .top, endPoint: .bottom)
                        .ignoresSafeArea(edges: fullscreen ? [.top, .horizontal] : [])
                )
                .frame(maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(false)
            Color.clear
                .frame(height: mode.usesPortraitActionRail ? 180 : (fullscreen ? 120 : 76))
                .background(
                    LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                        .ignoresSafeArea(edges: fullscreen ? [.bottom, .horizontal] : [])
                )
                .frame(maxHeight: .infinity, alignment: .bottom)
                .allowsHitTesting(false)

            VStack(spacing: 0) {
                topBar(mode: mode)
                    .padding(.horizontal, edge)
                    .padding(.top, fullscreen ? 8 : 6)
                Spacer(minLength: 0)
                if mode.usesPortraitActionRail {
                    portraitDramaInfo
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.leading, edge + 2)
                        .padding(.trailing, 72)
                        .padding(.bottom, 10)
                }
                bottomBar(mode: mode)
                    .padding(.horizontal, edge)
                    .padding(.bottom, fullscreen ? 8 : 6)
            }

            if !viewModel.isBusy, viewModel.errorMessage == nil {
                HStack(spacing: landscape ? 64 : 44) {
                    controlButton("backward.end.fill", size: 22, label: "上一集", enabled: viewModel.canGoPrevious) { viewModel.playPrevious() }
                    controlButton(viewModel.isPlaying ? "pause.fill" : "play.fill", size: fullscreen ? 40 : 34,
                                  label: viewModel.isPlaying ? "暂停" : "播放") { viewModel.togglePlay() }
                    controlButton("forward.end.fill", size: 22, label: "下一集", enabled: viewModel.canGoNext) { viewModel.playNext() }
                }
            }

            if fullscreen {
                lockButton.frame(maxWidth: .infinity, alignment: .leading).padding(.leading, landscape ? 16 : 20)
            }

            // 竖屏短剧全屏：右侧操作栏靠右下固定在进度条上方，不与中央播放控件和底部进度条争位置。
            if mode.usesPortraitActionRail, !showsEpisodeDrawer {
                portraitActionRail
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .padding(.trailing, 14)
                    .padding(.bottom, 76)
            }
        }
        .foregroundStyle(.white)
    }

    private func topBar(mode: VideoPlayerLayoutMode) -> some View {
        let fullscreen = mode.isFullscreen
        let landscape = mode.isLandscape
        return HStack(spacing: AppSpacing.xSmall) {
            Button {
                if fullscreen {
                    toggleFullscreen(currentlyFullscreen: true, landscape: landscape)
                } else {
                    requestExit()
                }
            } label: {
                Image(systemName: "chevron.backward").font(.system(size: 18, weight: .semibold)).appControlTarget()
            }
            .accessibilityLabel(fullscreen ? "退出全屏" : "返回")
            VStack(alignment: .leading, spacing: 1) {
                Text(viewModel.currentChapter.title).font(.system(size: fullscreen ? 16 : 14, weight: .semibold)).lineLimit(1)
                if landscape {
                    Text(viewModel.bookTitle).font(.caption).foregroundStyle(.white.opacity(0.7)).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            if surface.isPictureInPictureSupported {
                Button { surface.togglePictureInPicture() } label: {
                    Image(systemName: surface.isPictureInPictureActive ? "pip.exit" : "pip.enter")
                        .font(.system(size: 17)).appControlTarget()
                }
                .disabled(!surface.isPictureInPicturePossible)
                .opacity(surface.isPictureInPicturePossible ? 1 : 0.4)
                .accessibilityLabel("画中画")
            }
            rateMenu
            Menu {
                if viewModel.supportsBookshelf, !viewModel.isPersistedBookshelfEntry {
                    Button { saveToBookshelf() } label: { Label("加入书架", systemImage: "plus") }
                        .disabled(viewModel.isAddingToBookshelf)
                }
                Button { viewModel.retry() } label: { Label("重新获取地址", systemImage: "arrow.clockwise") }
                if viewModel.webFallback != nil {
                    Button { openWeb() } label: { Label("网页播放", systemImage: "safari") }
                }
            } label: {
                Image(systemName: "ellipsis").font(.system(size: 17, weight: .semibold)).appControlTarget()
            }
            .accessibilityLabel("更多")
        }
    }

    private func requestAuthLogin(reason: String) {
        SourceAuthRecoveryLauncher.requestLoginAndResume(
            sourceID: viewModel.currentChapter.sourceID,
            reason: reason,
            kind: .retryVideoPlayback,
            bookID: viewModel.bookID,
            chapterID: viewModel.currentChapter.id,
            dependencies: container.sourceAuthRecoveryDependencies,
            onUnavailable: { authUnavailableMessage = $0 },
            resume: { await viewModel.retryAfterAuthentication() }
        )
    }

    private func requestExit() {
        guard !didRequestExit, !viewModel.isAddingToBookshelf else { return }
        didRequestExit = true
        dismiss()
    }

    private func saveToBookshelf() {
        Task { @MainActor in
            do {
                try await viewModel.addToBookshelf()
            } catch {
                bookshelfSaveError = error.localizedDescription
            }
        }
    }

    private var rateMenu: some View {
        Menu {
            ForEach(VideoPlayerViewModel.rates.reversed(), id: \.self) { rate in
                Toggle(isOn: .radio(isOn: rate == viewModel.rate) {
                    guard rate != viewModel.rate else { return }
                    viewModel.rate = rate
                    scheduleAutoHide()
                }) {
                    Text(Self.rateText(rate))
                }
            }
        } label: {
            Text(viewModel.rate == 1 ? "倍速" : Self.rateText(viewModel.rate))
                .font(.system(size: 13, weight: .semibold))
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(Capsule().strokeBorder(.white.opacity(0.6), lineWidth: 1))
                .appControlTarget()
        }
        .accessibilityLabel("播放速度")
    }

    private func bottomBar(mode: VideoPlayerLayoutMode) -> some View {
        let fullscreen = mode.isFullscreen
        let landscape = mode.isLandscape
        return HStack(spacing: 12) {
            Text(VideoPlayerViewModel.timeText(scrubTime ?? viewModel.currentTime))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
            VideoScrubber(
                current: scrubTime ?? viewModel.currentTime,
                buffered: viewModel.bufferedTime,
                duration: viewModel.duration,
                onScrub: { time in
                    scrubTime = time
                    hideTask?.cancel()
                },
                onCommit: { time in
                    viewModel.seek(to: time)
                    scrubTime = nil
                    scheduleAutoHide()
                }
            )
            Text(VideoPlayerViewModel.timeText(viewModel.duration))
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.75))
            if mode.showsBottomEpisodeButton, viewModel.hasMultipleEpisodes {
                Button {
                    showsEpisodeDrawer = true
                    controlsVisible = false
                } label: {
                    Text("选集").appChromeFont(size: 14, weight: .semibold).appControlTarget()
                }
            }
            Button {
                toggleFullscreen(currentlyFullscreen: fullscreen, landscape: landscape)
            } label: {
                Image(systemName: fullscreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
                    .font(.system(size: 15, weight: .semibold))
                    .appControlTarget()
            }
            .accessibilityLabel(fullscreen ? "退出全屏" : "全屏")
        }
    }

    // MARK: - 竖屏短剧信息与右侧操作栏

    private var portraitDramaInfo: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(viewModel.bookTitle)
                .font(.system(size: 16, weight: .semibold))
                .lineLimit(1)
            HStack(spacing: 6) {
                Text("正在播放：\(viewModel.currentChapter.title)")
                    .lineLimit(1)
                if let source = viewModel.sourceName, !source.isEmpty {
                    Text("·")
                    Text(source).lineLimit(1)
                }
            }
            .font(.system(size: 12))
            .foregroundStyle(.white.opacity(0.78))
        }
        .shadow(color: .black.opacity(0.45), radius: 2, y: 1)
    }

    /// 竖屏全屏（9:16 短剧）时，右侧一列：选集、书架、网页。短剧式布局，不与底部进度条争位置。
    private var portraitActionRail: some View {
        VStack(spacing: 18) {
            if viewModel.hasMultipleEpisodes {
                railButton(icon: "list.bullet.rectangle", label: "选集") {
                    showsEpisodeDrawer = true
                    controlsVisible = false
                }
            }
            if viewModel.supportsBookshelf, !viewModel.isPersistedBookshelfEntry {
                railButton(
                    icon: viewModel.isAddingToBookshelf ? "hourglass" : "books.vertical",
                    label: viewModel.isAddingToBookshelf ? "加入中" : "书架",
                    enabled: !viewModel.isAddingToBookshelf
                ) {
                    saveToBookshelf()
                }
            }
            if viewModel.webFallback != nil {
                railButton(icon: "safari", label: "网页") {
                    openWeb()
                }
            }
        }
    }

    private func railButton(icon: String, label: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button {
            action()
            scheduleAutoHide()
        } label: {
            VStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 22, weight: .medium))
                Text(label).font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.45), radius: 3, y: 1)
            .frame(width: 48, height: 52)
            .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.5)
        .accessibilityLabel(label)
    }

    private var lockButton: some View {
        Button {
            isLocked.toggle()
            revealControls()
        } label: {
            Image(systemName: isLocked ? "lock.fill" : "lock.open.fill")
                .font(.system(size: 17))
                .foregroundStyle(.white)
                .frame(width: 40, height: 40)
                .background(Circle().fill(.black.opacity(0.35)))
                .appControlTarget()
        }
        .accessibilityLabel(isLocked ? "解锁屏幕" : "锁定屏幕")
    }

    private func controlButton(_ icon: String, size: CGFloat, label: String, enabled: Bool = true, action: @escaping () -> Void) -> some View {
        Button {
            action()
            scheduleAutoHide()
        } label: {
            Image(systemName: icon)
                .font(.system(size: size))
                .frame(width: size + 24, height: size + 24)
                .contentShape(Rectangle())
        }
        .disabled(!enabled)
        .opacity(enabled ? 1 : 0.35)
        .accessibilityLabel(label)
    }

    private var boostBadge: some View {
        Label("\(Self.rateText(viewModel.effectiveRate)) 快进中", systemImage: "forward.fill")
            .font(.system(size: 13, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Capsule().fill(.black.opacity(0.55)))
            .allowsHitTesting(false)
    }

    private func hudView(_ hud: HUD) -> some View {
        Group {
            switch hud {
            case .seek(let target, let delta):
                VStack(spacing: 4) {
                    Text("\(VideoPlayerViewModel.timeText(target)) / \(VideoPlayerViewModel.timeText(viewModel.duration))")
                        .font(.system(size: 20, weight: .semibold).monospacedDigit())
                    Text((delta >= 0 ? "快进 " : "快退 ") + "\(Int(abs(delta).rounded())) 秒")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.75))
                }
            case .brightness(let value):
                levelHUD(icon: "sun.max.fill", value: Double(value))
            case .volume(let value):
                levelHUD(icon: value <= 0.01 ? "speaker.slash.fill" : "speaker.wave.2.fill", value: Double(value))
            }
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(.black.opacity(0.62)))
        .allowsHitTesting(false)
    }

    private func levelHUD(icon: String, value: Double) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).font(.system(size: 16)).frame(width: 20)
            ProgressView(value: max(0, min(1, value))).progressViewStyle(.linear).tint(.white).frame(width: 120)
        }
    }

    private func episodeDrawer(width: CGFloat) -> some View {
        HStack(spacing: 0) {
            Color.black.opacity(0.001)
                .ignoresSafeArea()
                .contentShape(Rectangle())
                .onTapGesture { showsEpisodeDrawer = false }
            VStack(alignment: .leading, spacing: 0) {
                Text("选集").font(.headline).foregroundStyle(.white).padding(.horizontal, 20).padding(.vertical, 16)
                ScrollViewReader { reader in
                    ScrollView {
                        LazyVStack(spacing: 6) {
                            ForEach(viewModel.episodes, id: \.id) { episode in
                                let current = episode.id == viewModel.currentChapter.id
                                Button {
                                    viewModel.select(episode)
                                    showsEpisodeDrawer = false
                                } label: {
                                    HStack {
                                        Text(viewModel.episodeLabel(episode)).lineLimit(1)
                                        Spacer()
                                        if current { Image(systemName: "waveform").font(.caption) }
                                    }
                                    .font(.system(size: 14, weight: current ? .semibold : .regular))
                                    .foregroundStyle(current ? Color.accentColor : .white)
                                    .padding(.horizontal, 14)
                                    .frame(minHeight: AppControlMetrics.minimumTouchTarget)
                                    .background(RoundedRectangle(cornerRadius: 8).fill(.white.opacity(current ? 0.14 : 0.06)))
                                }
                                .id(episode.id)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.bottom, 20)
                    }
                    .onAppear { reader.scrollTo(viewModel.currentChapter.id, anchor: .center) }
                }
            }
            .frame(width: width)
            .frame(maxHeight: .infinity)
            .background(Color.black.opacity(0.86).ignoresSafeArea())
        }
    }

    // MARK: - 手势

    private func handle(_ gesture: VideoSurfaceGesture, fullscreen: Bool) {
        if showsEpisodeDrawer {
            if case .singleTap = gesture { showsEpisodeDrawer = false }
            return
        }
        if isLocked {
            if case .singleTap = gesture { controlsVisible.toggle(); if controlsVisible { scheduleAutoHide() } }
            return
        }
        switch gesture {
        case .singleTap:
            if controlsVisible { controlsVisible = false; hideTask?.cancel() } else { revealControls() }
        case .doubleTap:
            viewModel.togglePlay()
            revealControls()
        case .longPressBegan:
            guard viewModel.isPlaying else { return }
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            viewModel.setBoosting(true)
        case .longPressEnded:
            viewModel.setBoosting(false)
        case .panBegan(let axis, let location):
            switch axis {
            case .horizontal:
                guard viewModel.duration > 0 else { return }
                gestureBaseline = viewModel.currentTime
                hud = .seek(target: viewModel.currentTime, delta: 0)
            case .vertical:
                if location < 0.5 {
                    gestureBaseline = surface.brightness
                    hud = .brightness(surface.brightness)
                } else {
                    gestureBaseline = CGFloat(surface.volume)
                    hud = .volume(surface.volume)
                }
            }
        case .panChanged(_, let fraction):
            switch hud {
            case .seek:
                // 拖满整个画面宽度 ≈ 时长与 5 分钟中较小者，长片也能精细定位。
                let span = min(viewModel.duration, 300)
                let target = max(0, min(viewModel.duration, gestureBaseline + fraction * span))
                hud = .seek(target: target, delta: target - gestureBaseline)
            case .brightness:
                let value = max(0, min(1, gestureBaseline + fraction))
                surface.brightness = value
                hud = .brightness(value)
            case .volume:
                let value = Float(max(0, min(1, gestureBaseline + fraction)))
                surface.volume = value
                hud = .volume(value)
            case nil:
                break
            }
        case .panEnded:
            if case .seek(let target, _) = hud { viewModel.seek(to: target) }
            hud = nil
        }
    }

    // MARK: - 显隐

    private func revealControls(autoHide: Bool = true) {
        controlsVisible = true
        if autoHide { scheduleAutoHide() } else { hideTask?.cancel() }
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        hideTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled, viewModel.isPlaying, scrubTime == nil else { return }
            controlsVisible = false
        }
    }

    private func openWeb() {
        viewModel.pause()
        webRoute = viewModel.webFallback
    }

    static func rateText(_ rate: Float) -> String {
        rate == rate.rounded() ? String(format: "%.1fx", rate) : String(format: "%gx", rate)
    }
}

// MARK: - 进度条

/// 细进度条：已缓冲段 + 已播放段，拖动时加粗、拇指放大。
private struct VideoScrubber: View {
    let current: TimeInterval
    let buffered: TimeInterval
    let duration: TimeInterval
    let onScrub: (TimeInterval) -> Void
    let onCommit: (TimeInterval) -> Void
    @State private var isDragging = false

    var body: some View {
        GeometryReader { proxy in
            let width = proxy.size.width
            let progress = duration > 0 ? CGFloat(current / duration) : 0
            let buffer = duration > 0 ? CGFloat(min(buffered, duration) / duration) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(.white.opacity(0.25))
                Capsule().fill(.white.opacity(0.45)).frame(width: width * buffer)
                Capsule().fill(Color.accentColor).frame(width: width * progress)
                Circle()
                    .fill(.white)
                    .frame(width: isDragging ? 16 : 11, height: isDragging ? 16 : 11)
                    .shadow(color: .black.opacity(0.3), radius: 2)
                    .offset(x: width * progress - (isDragging ? 8 : 5.5))
            }
            .frame(height: isDragging ? 5 : 3)
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        guard duration > 0 else { return }
                        isDragging = true
                        onScrub(time(at: value.location.x, width: width))
                    }
                    .onEnded { value in
                        guard duration > 0 else { return }
                        isDragging = false
                        onCommit(time(at: value.location.x, width: width))
                    }
            )
            .animation(.easeOut(duration: 0.15), value: isDragging)
        }
        .frame(height: AppControlMetrics.minimumTouchTarget)
        .accessibilityElement()
        .accessibilityLabel("播放进度")
        .accessibilityValue("\(VideoPlayerViewModel.timeText(current)) / \(VideoPlayerViewModel.timeText(duration))")
        .accessibilityAdjustableAction { direction in
            switch direction {
            case .increment: onCommit(min(duration, current + 10))
            case .decrement: onCommit(max(0, current - 10))
            @unknown default: break
            }
        }
    }

    private func time(at x: CGFloat, width: CGFloat) -> TimeInterval {
        guard width > 0 else { return 0 }
        return duration * Double(max(0, min(1, x / width)))
    }
}

// MARK: - 竖屏剧集面板

private struct VideoEpisodePanel: View {
    @ScaledMetric(relativeTo: .footnote) private var cellWidth: CGFloat = 76
    @ObservedObject var viewModel: VideoPlayerViewModel

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(viewModel.bookTitle).font(.title3.weight(.semibold)).lineLimit(2)
                        HStack(spacing: 8) {
                            Text("正在播放：\(viewModel.currentChapter.title)").lineLimit(1)
                            if let source = viewModel.sourceName, !source.isEmpty {
                                Text("·")
                                Text(source).lineLimit(1)
                            }
                        }
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    }
                    if !viewModel.episodes.isEmpty {
                        HStack {
                            Text("选集").font(.headline)
                            Text("共 \(viewModel.episodes.count) 集").font(.footnote).foregroundStyle(.secondary)
                            Spacer()
                        }
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: cellWidth), spacing: 10)], spacing: 10) {
                            ForEach(viewModel.episodes, id: \.id) { episode in
                                episodeCell(episode)
                            }
                        }
                    }
                }
                .padding(AppSpacing.standard)
                .appReadableWidth(AppWideLayout.listWidth)
            }
            .onAppear { reader.scrollTo(viewModel.currentChapter.id, anchor: .center) }
            .onChange(of: viewModel.episodes.count) { _ in reader.scrollTo(viewModel.currentChapter.id, anchor: .center) }
        }
    }

    private func episodeCell(_ episode: ChapterItem) -> some View {
        let current = episode.id == viewModel.currentChapter.id
        return Button {
            viewModel.select(episode)
        } label: {
            HStack(spacing: 4) {
                if current { Image(systemName: "waveform").font(.system(size: 10, weight: .bold)) }
                Text(viewModel.episodeLabel(episode)).lineLimit(2).minimumScaleFactor(0.9)
            }
            .appFont(size: 13, weight: current ? .semibold : .regular)
            .foregroundStyle(current ? Color.accentColor : .primary)
            .padding(.horizontal, 8)
            .frame(maxWidth: .infinity, minHeight: AppControlMetrics.minimumTouchTarget)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(current ? Color.accentColor.opacity(0.12) : Color(uiColor: .secondarySystemBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(current ? Color.accentColor.opacity(0.6) : .clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .id(episode.id)
        .accessibilityAddTraits(current ? .isSelected : [])
    }
}

// MARK: - 横竖屏

struct VideoFullscreenTransition: Equatable {
    let nextPortraitFullscreen: Bool
    let requestedLandscape: Bool?
}

enum VideoPlayerLayoutMode: Equatable {
    case inlinePortrait
    case portraitFullscreen
    case landscapeFullscreen

    var isFullscreen: Bool { self != .inlinePortrait }
    var isLandscape: Bool { self == .landscapeFullscreen }
    var usesPortraitActionRail: Bool { self == .portraitFullscreen }
    var showsBottomEpisodeButton: Bool { self == .landscapeFullscreen }
}

/// 本窗口竖屏顶部安全区的记忆。
///
/// 必须把三种 0 分开：
/// - 还没有本窗口的有效采样（没挂窗 / 尺寸为 0，探针根本不上报）→ 不动记忆；
/// - 旋转过渡的临时 0（值刚变、还没稳定）→ 不动记忆，旋转回来仍按记住值留白；
/// - 已稳定的本窗口真实 0（外接屏 / 分屏确实没有刘海）→ 采用，记忆归 0。
///
/// 隐藏状态栏导致的假 0（刘海还在、窗口 top 却报 0）不在这里处理：
/// 探针采样前已由 `ScreenCutoutTopInsetCache` 补回物理刘海高度，传进来的 0 都是真 0。
///
/// 换窗口（外接屏、iPad 多窗口重排）整体作废旧窗口记忆，旧窗口的 59 不会带到真实 top=0 的新窗口。
struct WindowPortraitInsetMemory: Equatable {
    /// 0 值需要在同一窗口连续保持这么久才认作真实 0。
    /// 旋转过渡的临时 0 通常在几帧内就被新值覆盖；探针的复核上报间隔比这更长，稳定后必然满足。
    static let stableZeroInterval: TimeInterval = 0.5

    /// 记忆归属的窗口。
    private(set) var windowID: ObjectIdentifier?
    /// 已确认的竖屏顶部安全区。
    private(set) var rememberedTop: CGFloat = 0
    /// 待确认的 0 首次出现的时刻；nil 表示当前没有待确认的 0。
    private(set) var zeroCandidateSince: TimeInterval?

    /// 记录一次本窗口采样；返回 `rememberedTop` 是否变化。
    ///
    /// - Parameter countsAsPortrait: 本次采样是否代表竖屏布局。横屏样本不能写进竖屏记忆
    ///   （否则旋转回竖屏的过渡期会按 0 留白），但**换窗口的重置必须无条件生效**：
    ///   横屏时切到外接屏 / 多窗口重排，旧窗口的 59 不能带进新窗口。
    @discardableResult
    mutating func record(_ sample: WindowSafeAreaSample, countsAsPortrait: Bool = true) -> Bool {
        let before = rememberedTop
        // 换窗口才重置；暂时没挂窗（windowID 为 nil）不算换窗口，不能清掉记忆。
        if let id = sample.windowID, id != windowID {
            windowID = id
            rememberedTop = 0
            zeroCandidateSince = nil
        }
        // 横屏样本不改记忆、也不动 0 候选；还没有本窗口的有效采样同样不动记忆。
        guard countsAsPortrait, sample.isAttached, sample.hasValidBounds else {
            return rememberedTop != before
        }
        if sample.top > 0 {
            // 非 0 直接采用：让被隐形导航栏撑大的旧值能回落。
            zeroCandidateSince = nil
            rememberedTop = sample.top
        } else if let since = zeroCandidateSince {
            // 同一窗口里 0 已经保持了足够久：认作真实 0。
            if sample.timestamp - since >= Self.stableZeroInterval {
                zeroCandidateSince = nil
                rememberedTop = 0
            }
        } else {
            // 0 刚出现：先记下时刻，旋转过渡的临时 0 不会立刻被采用。
            zeroCandidateSince = sample.timestamp
        }
        return rememberedTop != before
    }
}

enum VideoFullscreenPolicy {
    static func prefersPortraitFullscreen(videoSize: CGSize) -> Bool {
        videoSize.width > 0 && videoSize.height > videoSize.width
    }

    static func layoutMode(isLandscapeContainer: Bool, isPortraitFullscreen: Bool) -> VideoPlayerLayoutMode {
        if isLandscapeContainer { return .landscapeFullscreen }
        return isPortraitFullscreen ? .portraitFullscreen : .inlinePortrait
    }

    /// 顶部留白：横屏全屏不留；竖屏（非全屏/竖屏全屏）取当前上报与记住的竖屏安全区较大者，
    /// 旋转回来上报为 0 时仍按记住值留白，返回按钮不与状态栏重叠。
    static func topSafeInset(mode: VideoPlayerLayoutMode, reported: CGFloat, rememberedPortrait: CGFloat) -> CGFloat {
        if mode.isLandscape { return 0 }
        return max(reported, rememberedPortrait)
    }

    /// 内容高度：容器高只扣一次顶部留白，与 padding 相加后总高等于容器高。
    static func contentHeight(containerHeight: CGFloat, topInset: CGFloat) -> CGFloat {
        max(0, containerHeight - topInset)
    }

    static func episodeDrawerWidth(for mode: VideoPlayerLayoutMode, containerWidth: CGFloat) -> CGFloat {
        guard !mode.isLandscape else { return 300 }
        return min(280, max(220, containerWidth * 0.74))
    }

    static func toggleAction(
        currentlyFullscreen: Bool,
        isLandscapeContainer: Bool,
        isPortraitFullscreen: Bool,
        videoSize: CGSize
    ) -> VideoFullscreenTransition {
        if currentlyFullscreen {
            return VideoFullscreenTransition(
                nextPortraitFullscreen: false,
                requestedLandscape: isLandscapeContainer ? false : nil
            )
        }
        if prefersPortraitFullscreen(videoSize: videoSize) {
            return VideoFullscreenTransition(
                nextPortraitFullscreen: true,
                requestedLandscape: nil
            )
        }
        return VideoFullscreenTransition(
            nextPortraitFullscreen: false,
            requestedLandscape: true
        )
    }
}
