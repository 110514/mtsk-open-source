//
//  LocalEPUBInlineMediaView.swift
//  mtsk
//
//  Single-owner playback controller + lightweight UIKit inline media view embedded in CoreText reflow EPUB slots.
//  Idle state shows a static poster frame (safe for page-curl mirroring & cell reuse).
//  Active playback mounts AVPlayerLayer in place and shares the live AVPlayer with LocalEPUBMediaSheet.
//

import AVFoundation
import Combine
import UIKit

private final class PlaybackEpochBox: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    func current() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func advance() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}

@MainActor
final class LocalEPUBPlaybackController: ObservableObject {
    static let shared = LocalEPUBPlaybackController(playbackOwnership: .shared)

    @Published private(set) var failureMessage: String?
    @Published private(set) var player: AVPlayer?
    private(set) var activeURL: URL?
    private(set) var isInFullscreen = false
    private weak var activeHost: LocalEPUBInlineMediaView?
    private var activeKind: LocalBookPublicationChapter.MediaData.Kind = .video
    private var playbackToken = 0
    private var hasUserPlaybackIntent = false

    private let playbackOwnership: PlaybackOwnership
    let playbackClaim = PlaybackOwnership.Claim(kind: .video, id: UUID())
    private let claimEpoch = PlaybackEpochBox()
    private var ownershipObserver: NSObjectProtocol?
    private nonisolated(unsafe) var timeObserver: Any?
    private nonisolated(unsafe) var statusObservation: NSKeyValueObservation?
    private nonisolated(unsafe) var timeControlObservation: NSKeyValueObservation?
    private nonisolated(unsafe) var failedToPlayObserver: NSObjectProtocol?
    private nonisolated(unsafe) var didPlayToEndObserver: NSObjectProtocol?

    init(playbackOwnership: PlaybackOwnership) {
        self.playbackOwnership = playbackOwnership
        let claim = playbackClaim
        ownershipObserver = playbackOwnership.observeOtherClaims(excluding: { claim }) { [weak self] in
            self?.handleExternalClaim()
        }
    }

    func togglePlayPause(url: URL, kind: LocalBookPublicationChapter.MediaData.Kind, host: LocalEPUBInlineMediaView) {
        if activeHost === host, let player, activeURL == url, player.timeControlStatus != .paused {
            claimEpoch.advance()
            hasUserPlaybackIntent = false
            player.pause()
            return
        }
        play(url: url, kind: kind, host: host)
    }

    func play(url: URL, kind: LocalBookPublicationChapter.MediaData.Kind, host: LocalEPUBInlineMediaView?) {
        if activeHost === host, let player, activeURL == url {
            hasUserPlaybackIntent = true
            claimEpoch.advance()
            claimAudio(kind: kind)
            player.play()
            return
        }
        stop()
        failureMessage = nil
        activeHost = host
        activeURL = url
        activeKind = kind
        hasUserPlaybackIntent = true
        playbackToken += 1
        claimEpoch.advance()

        let item = AVPlayerItem(url: url)
        let newPlayer = AVPlayer(playerItem: item)
        newPlayer.isMuted = host?.isMuted ?? false
        player = newPlayer

        attachObservers(to: newPlayer, item: item)
        claimAudio(kind: kind)
        host?.attachPlayer(newPlayer)
        newPlayer.play()
    }

    func beginFullscreen(url: URL, kind: LocalBookPublicationChapter.MediaData.Kind, host: LocalEPUBInlineMediaView?) {
        if activeHost !== host || player == nil || activeURL != url {
            play(url: url, kind: kind, host: host)
        }
        isInFullscreen = true
        host?.detachVideoLayerForFullscreen()
    }

    func endFullscreen() {
        guard isInFullscreen else { return }
        isInFullscreen = false
        if let host = activeHost, host.window != nil, let player {
            host.reattachAfterFullscreen(player: player)
        } else {
            stop()
        }
    }

    func setMuted(_ muted: Bool, for host: LocalEPUBInlineMediaView) {
        guard activeHost === host else { return }
        player?.isMuted = muted
    }

    func durationSeconds(for host: LocalEPUBInlineMediaView) -> Double? {
        guard activeHost === host, let raw = player?.currentItem?.duration else { return nil }
        let seconds = CMTimeGetSeconds(raw)
        return seconds.isFinite && seconds > 0 ? seconds : nil
    }

    func seek(fraction: Float, for host: LocalEPUBInlineMediaView) {
        guard activeHost === host, let duration = durationSeconds(for: host), let player else { return }
        player.seek(to: CMTime(seconds: Double(fraction) * duration, preferredTimescale: 600))
    }

    func stopIfHost(_ host: LocalEPUBInlineMediaView) {
        guard activeHost === host, !isInFullscreen else { return }
        stop()
    }

    func stop() {
        isInFullscreen = false
        teardownPlayer()
        let previousHost = activeHost
        activeHost = nil
        activeURL = nil
        failureMessage = nil
        previousHost?.resetToIdle()
    }

    private func claimAudio(kind: LocalBookPublicationChapter.MediaData.Kind) {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: kind == .video ? .moviePlayback : .default)
        try? session.setActive(true)
        playbackOwnership.claim(playbackClaim)
    }

    private func handleFailure(_ message: String) {
        failureMessage = message
        let host = activeHost
        teardownPlayer()
        if !isInFullscreen {
            activeHost = nil
            activeURL = nil
            host?.showError(message)
        }
    }

    private func handleExternalClaim() {
        claimEpoch.advance()
        hasUserPlaybackIntent = false
        player?.pause()
        activeHost?.updatePlayPauseIcon(isPlaying: false)
    }

    func captureTimeControlEvent() -> (token: Int, epoch: Int) {
        (playbackToken, claimEpoch.current())
    }

    func handleTimeControlStatusChange(token: Int, observedEpoch: Int, liveIsActiveOverride: Bool? = nil) {
        guard playbackToken == token, let currentPlayer = player else { return }
        let liveIsActive = liveIsActiveOverride ?? (currentPlayer.timeControlStatus != .paused)
        activeHost?.updatePlayPauseIcon(isPlaying: liveIsActive)
        guard liveIsActive else {
            hasUserPlaybackIntent = false
            return
        }
        guard observedEpoch == claimEpoch.current() else { return }
        // 仅允许当前仍处于用户起播态，或在全屏 AVKit 内由用户主动继续播放时重新主张播放所有权。
        guard hasUserPlaybackIntent || isInFullscreen else { return }
        hasUserPlaybackIntent = true
        if playbackOwnership.current != playbackClaim {
            claimAudio(kind: activeKind)
        }
    }

    private func teardownPlayer() {
        playbackToken += 1
        claimEpoch.advance()
        hasUserPlaybackIntent = false
        removeObservers()
        if let active = player {
            active.pause()
            active.replaceCurrentItem(with: nil)
            player = nil
        }
        playbackOwnership.releaseAndDeactivateSession(playbackClaim)
    }

    private func attachObservers(to activePlayer: AVPlayer, item: AVPlayerItem) {
        removeObservers()
        let token = playbackToken
        let epochBox = claimEpoch
        statusObservation = item.observe(\.status, options: [.initial, .new]) { [weak self] observed, _ in
            let status = observed.status
            let message = observed.error?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.playbackToken == token, status == .failed else { return }
                self.handleFailure(message ?? "当前媒体格式暂不支持直接播放，可在原书页面中查看。")
            }
        }
        failedToPlayObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] notification in
            let message = (notification.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? Error)?.localizedDescription
            MainActor.assumeIsolated {
                guard let self, self.playbackToken == token else { return }
                self.handleFailure(message ?? "媒体播放中断，可在原书页面中查看。")
            }
        }
        didPlayToEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.playbackToken == token else { return }
                self.hasUserPlaybackIntent = false
                self.player?.seek(to: .zero)
                if let host = self.activeHost {
                    host.updatePlayPauseIcon(isPlaying: false)
                    host.updateProgressUI(currentTime: 0, duration: self.durationSeconds(for: host))
                }
            }
        }
        timeControlObservation = activePlayer.observe(\.timeControlStatus, options: [.new]) { [weak self] _, _ in
            let observedEpoch = epochBox.current()
            Task { @MainActor [weak self] in
                self?.handleTimeControlStatusChange(token: token, observedEpoch: observedEpoch)
            }
        }
        let interval = CMTime(seconds: 0.5, preferredTimescale: 600)
        timeObserver = activePlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            MainActor.assumeIsolated {
                guard let self, self.playbackToken == token, let host = self.activeHost else { return }
                host.updateProgressUI(currentTime: CMTimeGetSeconds(time), duration: self.durationSeconds(for: host))
            }
        }
    }

    private func removeObservers() {
        statusObservation?.invalidate()
        statusObservation = nil
        timeControlObservation?.invalidate()
        timeControlObservation = nil
        if let failedToPlayObserver {
            NotificationCenter.default.removeObserver(failedToPlayObserver)
            self.failedToPlayObserver = nil
        }
        if let didPlayToEndObserver {
            NotificationCenter.default.removeObserver(didPlayToEndObserver)
            self.didPlayToEndObserver = nil
        }
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
    }
}

private final class InlineTouchShieldControl: UIControl {}

private final class InlineScrubSlider: UISlider {
    override func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        !(gestureRecognizer is UIPanGestureRecognizer)
    }
}

@MainActor
final class LocalEPUBInlineMediaView: UIControl, ReaderInlineCustomMediaView {
    private let media: LocalBookPublicationChapter.MediaData
    private let url: URL
    private let isDarkTheme: Bool
    private let hasPoster: Bool
    private let onWillStartPlayback: () -> Void
    private let onRequestFullscreen: () -> Void
    private let onOpenOriginal: () -> Void

    private let posterImageView = UIImageView()
    private let idleTitleLabel = UILabel()
    private let centerPlayButton = UIButton(type: .system)
    private let videoTapOverlay = UIControl()
    private let videoLayerContainer = UIView()
    private let playerLayer = AVPlayerLayer()

    private let controlsBar = InlineTouchShieldControl()
    private let audioCardShield = InlineTouchShieldControl()
    private let playPauseButton = UIButton(type: .system)
    private let scrubber = InlineScrubSlider()
    private let timeLabel = UILabel()
    private let muteButton = UIButton(type: .system)
    private let fullscreenButton = UIButton(type: .system)
    private let audioTitleLabel = UILabel()

    private let errorOverlay = InlineTouchShieldControl()
    private let errorLabel = UILabel()
    private let openOriginalButton = UIButton(type: .system)

    private var isScrubbing = false
    private var controlsVisible = true
    private(set) var isMuted = false

    init(
        frame: CGRect,
        media: LocalBookPublicationChapter.MediaData,
        url: URL,
        posterImage: UIImage?,
        isDarkTheme: Bool,
        onWillStartPlayback: @escaping () -> Void,
        onRequestFullscreen: @escaping () -> Void,
        onOpenOriginal: @escaping () -> Void
    ) {
        self.media = media
        self.url = url
        self.isDarkTheme = isDarkTheme
        self.hasPoster = posterImage != nil
        self.onWillStartPlayback = onWillStartPlayback
        self.onRequestFullscreen = onRequestFullscreen
        self.onOpenOriginal = onOpenOriginal
        super.init(frame: frame)
        configureUI(posterImage: posterImage)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    // MARK: - Setup & Layout

    private func configureUI(posterImage: UIImage?) {
        clipsToBounds = true
        layer.cornerCurve = .continuous
        shouldGroupAccessibilityChildren = true

        if media.kind == .video {
            layer.cornerRadius = 10
            backgroundColor = .black

            posterImageView.image = posterImage
            posterImageView.contentMode = .scaleAspectFit
            posterImageView.backgroundColor = .black
            posterImageView.isUserInteractionEnabled = false
            addSubview(posterImageView)

            idleTitleLabel.text = media.title
            idleTitleLabel.font = .systemFont(ofSize: 13, weight: .medium)
            idleTitleLabel.textColor = UIColor.white.withAlphaComponent(0.9)
            idleTitleLabel.textAlignment = .center
            idleTitleLabel.lineBreakMode = .byTruncatingTail
            idleTitleLabel.isHidden = hasPoster
            addSubview(idleTitleLabel)

            videoLayerContainer.isHidden = true
            videoLayerContainer.backgroundColor = .black
            videoLayerContainer.isUserInteractionEnabled = false
            playerLayer.videoGravity = .resizeAspect
            videoLayerContainer.layer.addSublayer(playerLayer)
            addSubview(videoLayerContainer)

            videoTapOverlay.isHidden = true
            videoTapOverlay.addTarget(self, action: #selector(toggleControlsVisibility), for: .touchUpInside)
            addSubview(videoTapOverlay)

            // 海报非按钮区域点击直接开始播放（UIControl 身份同时保证这类触摸不被翻页/菜单手势认领）。
            addTarget(self, action: #selector(handleIdleSurfaceTap), for: .touchUpInside)

            let playConfig = UIImage.SymbolConfiguration(pointSize: 22, weight: .semibold)
            centerPlayButton.setImage(UIImage(systemName: "play.fill", withConfiguration: playConfig), for: .normal)
            centerPlayButton.tintColor = .white
            centerPlayButton.backgroundColor = UIColor.black.withAlphaComponent(0.55)
            centerPlayButton.layer.cornerRadius = 26
            centerPlayButton.accessibilityLabel = "播放视频，\(media.title)"
            centerPlayButton.addTarget(self, action: #selector(handlePlayPause), for: .touchUpInside)
            addSubview(centerPlayButton)

            controlsBar.isHidden = true
            controlsBar.backgroundColor = UIColor.black.withAlphaComponent(0.62)
            addSubview(controlsBar)

            configureSharedControls(tint: .white)
            [playPauseButton, scrubber, timeLabel, muteButton, fullscreenButton].forEach(controlsBar.addSubview)
        } else {
            layer.cornerRadius = 12
            layer.borderWidth = 0.75
            let fg: UIColor = isDarkTheme ? .white : .label
            backgroundColor = (isDarkTheme ? UIColor.white : UIColor.black).withAlphaComponent(isDarkTheme ? 0.08 : 0.045)
            layer.borderColor = (isDarkTheme ? UIColor.white : UIColor.black).withAlphaComponent(0.14).cgColor

            addSubview(audioCardShield)
            audioTitleLabel.text = media.title
            audioTitleLabel.font = .systemFont(ofSize: 13, weight: .semibold)
            audioTitleLabel.textColor = fg
            audioTitleLabel.lineBreakMode = .byTruncatingTail
            addSubview(audioTitleLabel)

            configureSharedControls(tint: fg)
            playPauseButton.accessibilityLabel = "播放音频，\(media.title)"
            fullscreenButton.accessibilityLabel = "展开音频播放器"
            [playPauseButton, scrubber, timeLabel, fullscreenButton].forEach(addSubview)
        }

        errorOverlay.isHidden = true
        errorOverlay.backgroundColor = UIColor.black.withAlphaComponent(0.84)
        errorLabel.font = .systemFont(ofSize: 12, weight: .medium)
        errorLabel.textColor = .white
        errorLabel.textAlignment = .center
        errorLabel.numberOfLines = 2
        openOriginalButton.setTitle("在原书中打开", for: .normal)
        openOriginalButton.titleLabel?.font = .systemFont(ofSize: 12, weight: .semibold)
        openOriginalButton.setTitleColor(.white, for: .normal)
        openOriginalButton.backgroundColor = UIColor.white.withAlphaComponent(0.22)
        openOriginalButton.layer.cornerRadius = 8
        openOriginalButton.addTarget(self, action: #selector(handleOpenOriginal), for: .touchUpInside)
        errorOverlay.addSubview(errorLabel)
        errorOverlay.addSubview(openOriginalButton)
        addSubview(errorOverlay)
    }

    private static let controlIconConfig = UIImage.SymbolConfiguration(pointSize: 14, weight: .semibold)

    private func configureSharedControls(tint: UIColor) {
        playPauseButton.setImage(UIImage(systemName: "play.fill", withConfiguration: Self.controlIconConfig), for: .normal)
        playPauseButton.tintColor = tint
        playPauseButton.accessibilityLabel = "播放"
        playPauseButton.addTarget(self, action: #selector(handlePlayPause), for: .touchUpInside)

        scrubber.minimumValue = 0
        scrubber.maximumValue = 1
        scrubber.value = 0
        scrubber.minimumTrackTintColor = tint
        scrubber.maximumTrackTintColor = tint.withAlphaComponent(0.32)
        scrubber.accessibilityLabel = "播放进度"
        scrubber.addTarget(self, action: #selector(scrubberTouchDown), for: .touchDown)
        scrubber.addTarget(self, action: #selector(scrubberValueChanged), for: .valueChanged)
        scrubber.addTarget(self, action: #selector(scrubberTouchEnded), for: [.touchUpInside, .touchUpOutside, .touchCancel])

        timeLabel.font = .monospacedDigitSystemFont(ofSize: 10, weight: .regular)
        timeLabel.textColor = tint.withAlphaComponent(0.85)
        timeLabel.text = "00:00 / 00:00"
        timeLabel.textAlignment = .right

        muteButton.tintColor = tint
        muteButton.addTarget(self, action: #selector(handleToggleMute), for: .touchUpInside)
        updateMuteIcon()

        fullscreenButton.setImage(
            UIImage(systemName: "arrow.up.left.and.arrow.down.right", withConfiguration: Self.controlIconConfig),
            for: .normal
        )
        fullscreenButton.tintColor = tint
        fullscreenButton.accessibilityLabel = "全屏播放"
        fullscreenButton.addTarget(self, action: #selector(handleRequestFullscreen), for: .touchUpInside)
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let w = bounds.width
        let h = bounds.height
        guard w > 1, h > 1 else { return }

        if media.kind == .video {
            posterImageView.frame = bounds
            videoLayerContainer.frame = bounds
            videoTapOverlay.frame = bounds
            playerLayer.frame = videoLayerContainer.bounds
            let centerY = hasPoster ? (h - 52) / 2 : max(12, (h - 76) / 2)
            centerPlayButton.frame = CGRect(x: (w - 52) / 2, y: centerY, width: 52, height: 52)
            idleTitleLabel.frame = CGRect(x: 16, y: centerPlayButton.frame.maxY + 8, width: max(40, w - 32), height: 18)

            let barH: CGFloat = 38
            controlsBar.frame = CGRect(x: 0, y: max(0, h - barH), width: w, height: barH)
            playPauseButton.frame = CGRect(x: 4, y: 0, width: 34, height: barH)
            fullscreenButton.frame = CGRect(x: w - 38, y: 0, width: 34, height: barH)
            muteButton.frame = CGRect(x: w - 72, y: 0, width: 32, height: barH)
            let timeW: CGFloat = 76
            timeLabel.frame = CGRect(x: muteButton.frame.minX - timeW - 4, y: 0, width: timeW, height: barH)
            let scrubX = playPauseButton.frame.maxX + 4
            scrubber.frame = CGRect(x: scrubX, y: 0, width: max(32, timeLabel.frame.minX - scrubX - 6), height: barH)
        } else {
            audioCardShield.frame = bounds
            let pad: CGFloat = 10
            playPauseButton.frame = CGRect(x: pad, y: (h - 36) / 2, width: 36, height: 36)
            fullscreenButton.frame = CGRect(x: w - pad - 34, y: (h - 34) / 2, width: 34, height: 34)
            let contentX = playPauseButton.frame.maxX + 8
            let contentW = max(40, fullscreenButton.frame.minX - contentX - 8)
            let timeW: CGFloat = 78
            audioTitleLabel.frame = CGRect(x: contentX, y: 12, width: max(20, contentW - timeW - 6), height: 18)
            timeLabel.frame = CGRect(x: contentX + contentW - timeW, y: 12, width: timeW, height: 18)
            scrubber.frame = CGRect(x: contentX, y: 34, width: contentW, height: 28)
        }

        errorOverlay.frame = bounds
        let btnW: CGFloat = 104
        let btnH: CGFloat = 30
        if h < 90 {
            openOriginalButton.frame = CGRect(x: max(8, w - btnW - 10), y: (h - btnH) / 2, width: btnW, height: btnH)
            errorLabel.frame = CGRect(x: 12, y: 8, width: max(40, openOriginalButton.frame.minX - 20), height: max(20, h - 16))
        } else {
            let errH: CGFloat = 34
            let topY = max(8, (h - (errH + 8 + btnH)) / 2)
            errorLabel.frame = CGRect(x: 12, y: topY, width: max(40, w - 24), height: errH)
            openOriginalButton.frame = CGRect(x: (w - btnW) / 2, y: topY + errH + 8, width: btnW, height: btnH)
        }
    }

    // MARK: - Controller Callbacks & Actions

    private func setVideoActive(_ active: Bool, player: AVPlayer?, showControls: Bool) {
        guard media.kind == .video else { return }
        playerLayer.player = player
        videoLayerContainer.isHidden = !active
        videoTapOverlay.isHidden = !active
        centerPlayButton.isHidden = active
        idleTitleLabel.isHidden = active || hasPoster
        controlsBar.isHidden = !active || !showControls
    }

    private func updateMuteIcon() {
        muteButton.setImage(
            UIImage(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill", withConfiguration: Self.controlIconConfig),
            for: .normal
        )
        muteButton.accessibilityLabel = isMuted ? "取消静音" : "静音"
    }

    func attachPlayer(_ player: AVPlayer) {
        errorOverlay.isHidden = true
        controlsVisible = true
        setVideoActive(true, player: player, showControls: true)
        updatePlayPauseIcon(isPlaying: true)
    }

    func detachVideoLayerForFullscreen() {
        if media.kind == .video {
            playerLayer.player = nil
        }
    }

    func reattachAfterFullscreen(player: AVPlayer) {
        setVideoActive(true, player: player, showControls: controlsVisible)
        isMuted = player.isMuted
        updateMuteIcon()
        updatePlayPauseIcon(isPlaying: player.timeControlStatus != .paused)
        updateProgressUI(
            currentTime: CMTimeGetSeconds(player.currentTime()),
            duration: LocalEPUBPlaybackController.shared.durationSeconds(for: self)
        )
    }

    func resetToIdle() {
        setVideoActive(false, player: nil, showControls: false)
        errorOverlay.isHidden = true
        scrubber.value = 0
        timeLabel.text = "00:00 / 00:00"
        updatePlayPauseIcon(isPlaying: false)
    }

    func showError(_ message: String) {
        resetToIdle()
        errorLabel.text = message
        errorOverlay.isHidden = false
    }

    func updatePlayPauseIcon(isPlaying: Bool) {
        playPauseButton.setImage(
            UIImage(systemName: isPlaying ? "pause.fill" : "play.fill", withConfiguration: Self.controlIconConfig),
            for: .normal
        )
        playPauseButton.accessibilityLabel = isPlaying ? "暂停" : "播放"
    }

    func updateProgressUI(currentTime: Double, duration: Double?) {
        guard !isScrubbing else { return }
        let safeCurrent = currentTime.isFinite && currentTime >= 0 ? currentTime : 0
        if let duration, duration > 0 {
            scrubber.value = Float(min(1, max(0, safeCurrent / duration)))
            timeLabel.text = "\(Self.formatTime(safeCurrent)) / \(Self.formatTime(duration))"
        } else {
            timeLabel.text = "\(Self.formatTime(safeCurrent)) / --:--"
        }
    }

    func stopInlineMediaPlayback() {
        LocalEPUBPlaybackController.shared.stopIfHost(self)
    }

    override func willMove(toWindow newWindow: UIWindow?) {
        super.willMove(toWindow: newWindow)
        if newWindow == nil {
            stopInlineMediaPlayback()
        }
    }

    @objc private func handlePlayPause() {
        errorOverlay.isHidden = true
        onWillStartPlayback()
        LocalEPUBPlaybackController.shared.togglePlayPause(url: url, kind: media.kind, host: self)
    }

    @objc private func handleToggleMute() {
        isMuted.toggle()
        LocalEPUBPlaybackController.shared.setMuted(isMuted, for: self)
        updateMuteIcon()
    }

    @objc private func handleIdleSurfaceTap() {
        // 播放中触摸由全屏覆盖的 videoTapOverlay（切换控制条）与 controlsBar 各自处理，不在此处重复触发。
        guard media.kind == .video, videoLayerContainer.isHidden else { return }
        handlePlayPause()
    }

    @objc private func toggleControlsVisibility() {
        controlsVisible.toggle()
        controlsBar.isHidden = !controlsVisible
    }

    @objc private func scrubberTouchDown() { isScrubbing = true }

    @objc private func scrubberValueChanged() {
        guard let duration = LocalEPUBPlaybackController.shared.durationSeconds(for: self) else {
            scrubber.value = 0
            return
        }
        timeLabel.text = "\(Self.formatTime(Double(scrubber.value) * duration)) / \(Self.formatTime(duration))"
    }

    @objc private func scrubberTouchEnded() {
        defer { isScrubbing = false }
        guard LocalEPUBPlaybackController.shared.durationSeconds(for: self) != nil else {
            scrubber.value = 0
            return
        }
        LocalEPUBPlaybackController.shared.seek(fraction: scrubber.value, for: self)
    }

    @objc private func handleRequestFullscreen() {
        onWillStartPlayback()
        LocalEPUBPlaybackController.shared.beginFullscreen(url: url, kind: media.kind, host: self)
        onRequestFullscreen()
    }

    @objc private func handleOpenOriginal() {
        LocalEPUBPlaybackController.shared.stop()
        onOpenOriginal()
    }

    private static func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "00:00" }
        let total = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
