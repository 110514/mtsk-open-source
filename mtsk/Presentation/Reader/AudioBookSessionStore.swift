import Combine
import Foundation
import SwiftUI

@MainActor
enum MiniPillActivationClock {
    private static var sequence: UInt64 = 0

    static func next() -> UInt64 {
        sequence &+= 1
        return sequence
    }
}

enum ActiveMiniPillKind: Equatable {
    case none
    case readAloud
    case audioBook
}

/// 全局有声书播放会话容器：
/// 让用户从 `AudioBookPlayerView` 点击返回到书架或详情页时保持连续播放，
/// 并通过底部悬浮球随时控制或重回播放器页面。
@MainActor
final class AudioBookSessionStore: ObservableObject {
    static let shared = AudioBookSessionStore()

    @Published private(set) var activeViewModel: AudioBookPlayerViewModel?
    @Published var isFullPlayerPresented: Bool = false
    @Published private(set) var visiblePlayerCount: Int = 0
    @Published private(set) var miniPillActivationSequence: UInt64 = 0

    private var viewModelCancellable: AnyCancellable?
    private var startupTask: Task<Void, Never>?
    var artworkLoader: PlaybackArtworkLoader?

    var isMiniPillVisible: Bool {
        guard let activeViewModel, !activeViewModel.hasLeftSession else { return false }
        return visiblePlayerCount == 0 && !isFullPlayerPresented
    }

    var isMiniPillActivelyPlaying: Bool {
        guard let activeViewModel, !activeViewModel.hasLeftSession else { return false }
        return activeViewModel.isPlaying || activeViewModel.isLoadingURL
    }

    static func resolveActiveMiniPill(
        readAloudVisible: Bool,
        readAloudActive: Bool,
        readAloudSequence: UInt64,
        audioBookVisible: Bool,
        audioBookActive: Bool,
        audioBookSequence: UInt64
    ) -> ActiveMiniPillKind {
        switch (readAloudVisible, audioBookVisible) {
        case (false, false):
            return .none
        case (true, false):
            return .readAloud
        case (false, true):
            return .audioBook
        case (true, true):
            if audioBookActive != readAloudActive {
                return audioBookActive ? .audioBook : .readAloud
            }
            return audioBookSequence >= readAloudSequence ? .audioBook : .readAloud
        }
    }

    /// 进入有声书时解析会话：
    /// - 若已经是同一本书，直接复用在播 `AudioBookPlayerViewModel`（若指定了不同章节则切章），避免重头断流；
    /// - 若切换到另一本书，先保存并停掉上一本，再注册新会话。
    func resolveSession(
        with candidate: AudioBookPlayerViewModel,
        switchingToSelectedChapter: Bool = false
    ) -> AudioBookPlayerViewModel {
        if let existing = activeViewModel,
           !existing.hasLeftSession,
           existing.bookID == candidate.bookID {
            existing.adoptChaptersIfNeeded(candidate.chapters)
            let candidateURL = candidate.currentChapter.url.trimmingCharacters(in: .whitespacesAndNewlines)
            if switchingToSelectedChapter,
               !candidateURL.isEmpty,
               candidate.currentChapter.id != existing.currentChapter.id || candidate.currentChapter.url != existing.currentChapter.url {
                existing.selectChapter(candidate.currentChapter)
            }
            return existing
        }

        if let existing = activeViewModel, existing !== candidate {
            let wasConfirmed = existing.captureAndInvalidateForExit()
            if wasConfirmed {
                Task { await existing.saveProgress(notifyBookshelf: true, confirmedForExit: true) }
            }
            existing.leave()
        }

        attach(candidate)
        return candidate
    }

    func playerDidAppear(_ viewModel: AudioBookPlayerViewModel) {
        if activeViewModel !== viewModel, !viewModel.hasLeftSession {
            if let existing = activeViewModel {
                let wasConfirmed = existing.captureAndInvalidateForExit()
                if wasConfirmed {
                    Task { await existing.saveProgress(notifyBookshelf: true, confirmedForExit: true) }
                }
                existing.leave()
            }
            attach(viewModel)
        } else if activeViewModel === viewModel {
            miniPillActivationSequence = MiniPillActivationClock.next()
        }
        visiblePlayerCount += 1
        guard activeViewModel === viewModel, startupTask == nil else { return }
        // Opening the first chapter belongs to the listening session so collapsing
        // the full-screen view during loading also keeps playback alive.
        startupTask = Task { [weak self] in
            await viewModel.start()
            guard let self, self.activeViewModel === viewModel else { return }
            self.startupTask = nil
        }
    }

    func playerDidDisappear(_ viewModel: AudioBookPlayerViewModel) {
        visiblePlayerCount = max(0, visiblePlayerCount - 1)
        guard activeViewModel === viewModel, visiblePlayerCount == 0 else { return }
        Task { await viewModel.saveProgress(notifyBookshelf: true, readingUpdateSource: .actualReading) }
    }

    /// 有声书统一呈现：书架、详情页、目录都从这里打开播放器，由根视图以全屏方式呈现，
    /// 不再各自推进导航栈（以前从目录点章节、从详情点收听会推一页，从悬浮球回来又是全屏）。
    /// 同一本书复用在播会话，规则与 `resolveSession` 一致。
    @discardableResult
    func presentFullPlayer(
        with candidate: AudioBookPlayerViewModel,
        switchingToSelectedChapter: Bool = false
    ) -> AudioBookPlayerViewModel {
        let resolved = resolveSession(with: candidate, switchingToSelectedChapter: switchingToSelectedChapter)
        openFullPlayer()
        return resolved
    }

    func openFullPlayer() {
        guard let activeViewModel, !activeViewModel.hasLeftSession else { return }
        miniPillActivationSequence = MiniPillActivationClock.next()
        isFullPlayerPresented = true
    }

    func collapseFullPlayer(for viewModel: AudioBookPlayerViewModel) -> Bool {
        guard activeViewModel === viewModel, isFullPlayerPresented else { return false }
        isFullPlayerPresented = false
        return true
    }

    func notePlaybackActivated(ifMatching viewModel: AudioBookPlayerViewModel) {
        guard activeViewModel === viewModel, !viewModel.hasLeftSession else { return }
        miniPillActivationSequence = MiniPillActivationClock.next()
    }

    func stop(savingProgress: Bool = true) {
        guard let vm = activeViewModel else { return }
        cancelStartup()
        isFullPlayerPresented = false
        visiblePlayerCount = 0
        activeViewModel = nil
        viewModelCancellable = nil
        let wasConfirmed = vm.captureAndInvalidateForExit()
        Task {
            if savingProgress && wasConfirmed {
                await vm.saveProgress(notifyBookshelf: true, confirmedForExit: true)
            }
            vm.leave()
        }
    }

    func clearIfMatching(_ viewModel: AudioBookPlayerViewModel) {
        guard activeViewModel === viewModel else { return }
        cancelStartup()
        isFullPlayerPresented = false
        visiblePlayerCount = 0
        activeViewModel = nil
        viewModelCancellable = nil
    }

    private func cancelStartup() {
        startupTask?.cancel()
        startupTask = nil
    }

    private func attach(_ viewModel: AudioBookPlayerViewModel) {
        cancelStartup()
        if let artworkLoader { viewModel.artworkLoader = artworkLoader }
        activeViewModel = viewModel
        miniPillActivationSequence = MiniPillActivationClock.next()
        viewModelCancellable = viewModel.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.objectWillChange.send()
            }
    }
}
