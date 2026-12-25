//
//  ReadAloudMiniPillBar.swift
//  mtsk
//
//  Created by Antigravity on 2026/9/18.
//

import SwiftUI

/// 朗读会话的悬浮胶囊：外观、拖动和位置存档都在 `ListeningMiniPill`（与有声书共用），这里只提供内容。
struct ReadAloudMiniPillBar: View {
    @ObservedObject var sessionStore: ReadAloudSessionStore = .shared

    /// 全屏本地阅读器和应用根视图各自负责呈现播放器。
    let onOpenPlayer: () -> Void

    var body: some View {
        GeometryReader { geometry in
            pill(in: geometry)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .transition(.scale(scale: 0.85).combined(with: .opacity))
                .zIndex(9999)
        }
    }

    private func pill(in geometry: GeometryProxy) -> some View {
        ListeningMiniPill(
            content: ListeningMiniPillContent(
                bookTitle: sessionStore.bookTitle,
                chapterOrdinal: sessionStore.displayChapterOrdinal,
                chapterTitle: sessionStore.currentChapterTitle,
                sourceID: sessionStore.foregroundSourceID ?? "",
                coverURL: sessionStore.coverURL,
                coverLocalPath: sessionStore.coverLocalPath,
                coverImage: sessionStore.coverImage,
                coverSourceType: nil,
                isPlaying: sessionStore.isPlaying,
                isLoading: sessionStore.isMiniPillActivelyPlaying && !sessionStore.isPlaying,
                chapterProgress: sessionStore.chapterProgress,
                onTogglePlayback: { sessionStore.togglePlayPause() },
                onOpenPlayer: onOpenPlayer,
                onClose: {
                    withAnimation(AppMotion.standard) {
                        ListeningMiniPillDismissal.shared.dismissReadAloud(sessionStore)
                    }
                }
            ),
            containerSize: geometry.size,
            safeAreaInsets: geometry.safeAreaInsets
        )
    }
}

struct ListeningMiniPillUndoOverlay: View {
    let pending: ListeningMiniPillDismissal.Pending

    var body: some View {
        GeometryReader { geometry in
            ListeningMiniPillUndoBar(pending: pending) {
                withAnimation(AppMotion.standard) { ListeningMiniPillDismissal.shared.undo() }
            }
            .padding(.horizontal, AppSpacing.extraLarge)
            .padding(.bottom, max(16, geometry.safeAreaInsets.bottom + 12))
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .transition(.move(edge: .bottom).combined(with: .opacity))
        .zIndex(9999)
    }
}
