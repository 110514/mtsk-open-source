import SwiftUI

/// 有声书会话的悬浮胶囊：外观、拖动和位置存档都在 `ListeningMiniPill`（与朗读共用），这里只提供内容。
/// 以前单独一套（高 54、只记左右、拖动阈值 8、存档键 `readAloud.miniPill.pinnedTrailing`），L3 起废弃。
struct AudioBookMiniPillBar: View {
    @ObservedObject var sessionStore: AudioBookSessionStore
    @ObservedObject var viewModel: AudioBookPlayerViewModel

    /// 宿主经 GeometryReader 传入（RootView 全局悬浮层）。
    var containerSize: CGSize = .zero
    var safeAreaInsets: EdgeInsets = EdgeInsets()

    var body: some View {
        ListeningMiniPill(
            content: ListeningMiniPillContent(
                bookTitle: viewModel.bookTitle,
                chapterOrdinal: viewModel.currentChapterOrdinal,
                chapterTitle: viewModel.currentChapterTitle,
                sourceID: viewModel.currentChapter.sourceID,
                coverURL: viewModel.bookCoverURL ?? "",
                coverLocalPath: viewModel.bookCoverLocalPath,
                coverImage: nil,
                coverSourceType: "audio",
                isPlaying: viewModel.isPlaying,
                isLoading: viewModel.isLoadingURL,
                chapterProgress: viewModel.chapterProgressFraction,
                onTogglePlayback: { viewModel.togglePlayPause() },
                onOpenPlayer: { sessionStore.openFullPlayer() },
                onClose: {
                    withAnimation(AppMotion.standard) {
                        ListeningMiniPillDismissal.shared.dismissAudioBook(sessionStore)
                    }
                }
            ),
            containerSize: containerSize,
            safeAreaInsets: safeAreaInsets
        )
    }
}
