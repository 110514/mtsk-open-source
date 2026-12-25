//
//  ChapterListView.swift
//  mtsk
//
//  Created by Codex on 2026/3/19.
//

import SwiftUI

struct ChapterListView: View {
    private enum ActiveDestination: Identifiable {
        case text(ChapterItem)
        case comic(ComicLaunchContext)
        case video(VideoPlayerViewModel)

        var id: String {
            switch self {
            case .text(let chapter): return "text:\(chapter.id)"
            case .comic: return "comic"
            case .video: return "video"
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var container: DependencyContainer
    @State private var cachedChapterIDs: Set<String> = []
    @ObservedObject var viewModel: ChapterListViewModel
    /// 本地书沿用同一目录页面，章节点击交给持有本地阅读器的上层层级处理。
    private let onOpenLocalChapter: ((ChapterItem) -> Void)?
    /// 目录本身位于卡片式详情里时，选中章节后的阅读器改用全屏模态。
    private let presentsReadersFullScreen: Bool
    @ObservedObject private var audioBookSession = AudioBookSessionStore.shared
    @AppStorage("fanjianZi") private var globalFanjianMode = 0
    @State private var isReversed = false
    @State private var catalogSearchText = ""
    @State private var activeDestination: ActiveDestination?
    @State private var isSourceSwitchPresented = false

    init(
        viewModel: ChapterListViewModel,
        presentsReadersFullScreen: Bool = false,
        onOpenLocalChapter: ((ChapterItem) -> Void)? = nil
    ) {
        self.viewModel = viewModel
        self.presentsReadersFullScreen = presentsReadersFullScreen
        self.onOpenLocalChapter = onOpenLocalChapter
    }

    private var isLocalBook: Bool { onOpenLocalChapter != nil }

    var body: some View {
        CatalogPageView(
            chapters: viewModel.chapters,
            currentChapterID: isLocalBook ? localCurrentChapterID : currentChapter?.id,
            cachedChapterIDs: isLocalBook ? [] : cachedChapterIDs,
            bookmarks: [],
            showsBookmarks: false,
            isLoading: isLocalBook ? false : viewModel.isLoading,
            errorMessage: isLocalBook ? nil : viewModel.errorMessage,
            isReversed: $isReversed,
            selectedSegment: .constant(0),
            searchText: $catalogSearchText,
            onClose: dismiss.callAsFunction,
            onSelectChapter: { chapter in
                if let onOpenLocalChapter {
                    onOpenLocalChapter(chapter)
                    return
                }
                switch viewModel.effectiveDestinationKind {
                case .audio:
                    // 有声书统一由根视图全屏呈现，不推进目录所在的导航栈。
                    audioBookSession.presentFullPlayer(
                        with: viewModel.makeAudioPlayerViewModel(for: chapter),
                        switchingToSelectedChapter: true
                    )
                case .comic:
                    activeDestination = .comic(viewModel.makeComicLaunchContext(for: chapter))
                case .video:
                    Task {
                        let source = try? await container.sourceRepository.resolveBookSource(
                            alias: viewModel.detail.sourceID
                        )
                        let route = VideoReaderRoute(
                            title: viewModel.detail.displayTitle,
                            sourceURL: viewModel.detail.url ?? ReadingDataHealth.detailURL(from: viewModel.bookID),
                            baseURL: source?.normalized.sourceUrl,
                            coverURL: viewModel.detail.cover,
                            sourceKey: source?.cookiePartitionKey
                        )
                        activeDestination = .video(
                            viewModel.makeVideoPlayerViewModel(
                                for: chapter,
                                sourceRepository: container.sourceRepository,
                                webFallback: route
                            )
                        )
                    }
                case .text:
                    activeDestination = .text(chapter)
                }
            },
            onSelectBookmark: { _ in },
            onRefresh: isLocalBook ? nil : {
                Task { await viewModel.load(forceRefresh: true) }
            },
            onSwitchSource: isLocalBook ? nil : {
                isSourceSwitchPresented = true
            },
            catalogSnapshot: viewModel.catalogSnapshot,
            accent: XiangseStyle.accent,
            conversionMode: isLocalBook ? 0 : globalFanjianMode
        )
        .task {
            guard !isLocalBook else { return }
            await viewModel.loadIfNeeded()
        }
        .modifier(CatalogCacheMarks(
            snapshot: viewModel.catalogSnapshot, bookID: viewModel.bookID, sourceID: viewModel.detail.sourceID,
            bookURL: viewModel.catalogCacheBookURL, cachedIDs: $cachedChapterIDs
        ))
        .onAppear {
            guard !isLocalBook else { return }
            Task { await viewModel.refreshProgress() }
        }
        .sheet(isPresented: $isSourceSwitchPresented) {
            CompatibleNavigationRoot {
                SourceSwitchPage(
                    sources: viewModel.availableSources,
                    unmatchedSources: viewModel.unmatchedAlternativeSources,
                    retryingSourceID: viewModel.retryingSourceID,
                    currentSourceID: viewModel.detail.sourceID,
                    currentSourceName: viewModel.detail.sourceName,
                    currentSourceType: viewModel.effectiveSourceType,
                    isLoading: viewModel.isLoadingSources,
                    progress: viewModel.sourceSearchProgress,
                    errorMessage: viewModel.sourceSearchErrorMessage ?? viewModel.errorMessage,
                    conflict: $viewModel.sourceSwitchConflict,
                    onOpenExisting: { conflict in
                        await viewModel.openExistingTargetBook(conflict)
                    },
                    onForceOverwrite: { conflict in
                        await viewModel.forceSwitchToSource(conflict)
                    },
                    onSelect: { source in
                        await viewModel.switchToSource(source)
                    },
                    onRetry: {
                        await viewModel.loadAvailableSources(forceRefresh: true)
                    },
                    onStop: { viewModel.cancelAlternativeSourceSearch() },
                    onDisable: { source in
                        (try? await viewModel.disableAlternativeSource(source)) != nil
                    },
                    onDisableUnmatched: { item in
                        (try? await viewModel.disableAlternativeSource(sourceID: item.sourceID)) != nil
                    },
                    onRate: { source, score in viewModel.rateAlternativeSource(source, score: score) },
                    onLoginSource: { sourceID, preferredURL in
                        SourceSwitchAuthLauncher.openLogin(
                            sourceID: sourceID,
                            preferredURL: preferredURL,
                            dependencies: container.sourceSwitchAuthDependencies,
                            onCompleted: {
                                if !viewModel.isLoadingSources,
                                   viewModel.unmatchedAlternativeSources.contains(where: { $0.sourceID == sourceID }) {
                                    await viewModel.retryUnmatchedAlternativeSource(sourceID: sourceID)
                                } else {
                                    await viewModel.loadAvailableSources(forceRefresh: true)
                                }
                            }
                        )
                    },
                    onOpenOriginWebPage: { sourceID, preferredURL in
                        SourceSwitchAuthLauncher.openOriginWebPage(
                            sourceID: sourceID,
                            preferredURL: preferredURL,
                            dependencies: container.sourceSwitchAuthDependencies,
                            onDisableSource: {
                                try await viewModel.disableAlternativeSource(sourceID: sourceID)
                            },
                            onCompleted: {
                                if !viewModel.isLoadingSources,
                                   viewModel.unmatchedAlternativeSources.contains(where: { $0.sourceID == sourceID }) {
                                    await viewModel.retryUnmatchedAlternativeSource(sourceID: sourceID)
                                } else {
                                    await viewModel.loadAvailableSources(forceRefresh: true)
                                }
                            }
                        )
                    },
                    onRetryUnmatchedSource: { item in
                        Task {
                            await viewModel.retryUnmatchedAlternativeSource(sourceID: item.sourceID)
                        }
                    },
                    closeStyle: .close
                )
                .task {
                    await viewModel.loadAvailableSources()
                }
            }
        }
        .compatibleReaderDestination(item: $activeDestination, usesFullScreenCover: presentsReadersFullScreen) { destination in
            if presentsReadersFullScreen {
                CompatibleNavigationRoot {
                    activeDestinationView(destination)
                }
            } else {
                activeDestinationView(destination)
            }
        }
        .hidesNavigationBarCompat()
        .hidesTabBarOnPush()
        .pageLifecycleLog("ChapterListView") {
            "chapters=\(viewModel.chapters.count) loading=\(viewModel.isLoading) reversed=\(isReversed)"
        }
    }

    @ViewBuilder
    private func activeDestinationView(_ destination: ActiveDestination) -> some View {
        switch destination {
        case .text(let chapter):
            ReaderView(viewModel: viewModel.makeReaderViewModel(for: chapter))
        case .comic(let context):
            ComicReaderBootstrapView(
                context: context,
                container: container,
                onDismiss: { activeDestination = nil }
            )
        case .video(let playerVM):
            VideoPlayerView(viewModel: playerVM)
        }
    }

    private var localCurrentChapterID: String? {
        guard let url = viewModel.progress?.chapterURL else { return nil }
        return viewModel.chapters.first(where: { $0.url == url })?.id
    }

    private var currentChapter: ChapterItem? {
        Self.resolvedCurrentChapter(
            bookID: viewModel.bookID,
            supportsAudioPlayer: viewModel.supportsAudioPlayer,
            catalogSnapshot: viewModel.catalogSnapshot,
            progress: viewModel.progress,
            activeAudioSession: audioBookSession.activeViewModel
        )
    }

    static func resolvedCurrentChapter(
        bookID: String,
        supportsAudioPlayer: Bool,
        catalogSnapshot: ChapterCatalogSnapshot,
        progress: ReadingProgressEntry?,
        activeAudioSession: AudioBookPlayerViewModel?
    ) -> ChapterItem? {
        if supportsAudioPlayer,
           let activeAudio = activeAudioSession,
           !activeAudio.hasLeftSession,
           activeAudio.bookID == bookID {
            let playing = activeAudio.currentChapter
            if let matched = AudioBookPlayerViewModel.matchingChapter(for: playing, in: catalogSnapshot.chapters) {
                return matched
            }
            if let matched = catalogSnapshot.firstProgressMatch(url: playing.url, title: playing.title, includingEmptyURL: false) {
                return matched
            }
        }
        guard let progress else { return nil }
        if let chapterID = progress.locator?.chapterID,
           let offset = catalogSnapshot.firstOffsetByID[chapterID],
           catalogSnapshot.chapters.indices.contains(offset) {
            return catalogSnapshot.chapters[offset]
        }
        if let matched = catalogSnapshot.firstProgressMatch(url: progress.chapterURL, title: progress.chapterTitle, includingEmptyURL: false) {
            return matched
        }
        if supportsAudioPlayer, let locator = progress.locator {
            let synthetic = ChapterItem(
                sourceID: locator.sourceID,
                title: progress.chapterTitle,
                url: progress.chapterURL,
                index: locator.chapterIndex
            )
            return AudioBookPlayerViewModel.matchingChapter(for: synthetic, in: catalogSnapshot.chapters)
        }
        return nil
    }
}
