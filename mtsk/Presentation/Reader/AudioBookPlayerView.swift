//
//  AudioBookPlayerView.swift
//  mtsk
//
//  Created by Codex on 2026/8/15.
//

import SwiftUI

struct AudioBookPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var container: DependencyContainer
    @ObservedObject var viewModel: AudioBookPlayerViewModel
    @State private var isChapterListPresented = false
    @State private var isChapterListReversed = false
    @State private var chapterListSearchText = ""
    @State private var bookshelfSaveError: String?
    @State private var authUnavailableMessage: String?
    @State private var didRequestExit = false
    @State private var contentRuleSource: LegadoBookSource?
    @State private var showsTranscript = false
    @State private var isShowingTimerDialog = false

    /// 与朗读同一套档位。
    static var speeds: [Double] { ListeningSpeed.presets }

    var body: some View {
        VStack(spacing: 0) {
            topBar

            Spacer(minLength: 12)

            VStack(spacing: 18) {
                coverPlaceholder

                VStack(spacing: 6) {
                    Text(viewModel.bookTitle)
                        .appChromeFont(size: 22, weight: .semibold)
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.center)
                        .modifier(AppTitleSafeRange(
                            text: viewModel.bookTitle,
                            designSize: 22,
                            weight: .semibold,
                            dynamicTypeCap: AppScaledFont.chromeCap,
                            preferredLines: 1,
                            scaleFloor: 0.75,
                            maxLines: 3
                        ))
                    if let author = viewModel.bookAuthor, !author.isEmpty {
                        Text(author)
                            .appChromeFont(size: 15)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }

                Text(viewModel.currentChapterTitle)
                    .appChromeFont(size: 17, weight: .medium)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, AppSpacing.extraLarge)
            }

            Spacer(minLength: 12)

            if viewModel.isLoadingURL {
                ProgressView("正在获取音频…")
                    .padding(.bottom, AppSpacing.compact)
            }

            if let errorMessage = viewModel.errorMessage, !errorMessage.isEmpty {
                VStack(spacing: AppSpacing.small) {
                    Text(errorMessage)
                        .appChromeFont(size: 14)
                        .foregroundStyle(.red)
                        .multilineTextAlignment(.center)
                    HStack(spacing: AppSpacing.compact) {
                        if viewModel.accessFailure?.kind == .authentication {
                            Button("登录后重试") {
                                requestAuthLogin(reason: errorMessage)
                            }
                            .buttonStyle(AppPrimaryButtonStyle())
                        }
                        Button("重试") {
                            viewModel.retry()
                        }
                        .buttonStyle(AppSecondaryButtonStyle())
                    }
                }
                .padding(.horizontal, AppSpacing.extraLarge)
                .padding(.bottom, AppSpacing.compact)
            }

            VStack(spacing: 2) {
                ListeningProgressBar(
                    position: viewModel.currentTime,
                    total: viewModel.duration,
                    onSeek: { viewModel.seek(to: $0) },
                    onStep: { viewModel.skip(by: $0) }
                )
                .padding(.horizontal, AppSpacing.extraLarge)
                controls
                    .padding(.horizontal, AppSpacing.compact)
                toolbar
                    .padding(.horizontal, AppSpacing.large)
            }
            .padding(.bottom, AppSpacing.small)
        }
        .background(InkPaper.pageCanvas)
        .onAppear {
            AudioBookSessionStore.shared.playerDidAppear(viewModel)
        }
        .task(id: viewModel.currentChapter.sourceID) {
            contentRuleSource = nil
            let stored = try? await container.sourceRepository.fetchSource(alias: viewModel.currentChapter.sourceID)
            if !Task.isCancelled { contentRuleSource = stored?.normalized.legadoSource }
        }
        .onDisappear {
            AudioBookSessionStore.shared.playerDidDisappear(viewModel)
        }
        .sheet(isPresented: $isChapterListPresented) {
            chapterListSheet
        }
        .confirmationDialog("定时停止播放", isPresented: $isShowingTimerDialog, titleVisibility: .visible) {
            ForEach(Self.timerOptions, id: \.option) { item in
                Button {
                    viewModel.setSleepTimer(item.option)
                } label: {
                    Label(
                        item.title,
                        systemImage: viewModel.sleepTimerOption == item.option ? "checkmark.circle.fill" : "circle"
                    )
                }
            }
            Button("取消", role: .cancel) {}
        }
        .sheet(isPresented: $showsTranscript) {
            if let contentRuleSource {
                AudioBookSourceTranscriptSheet(
                    viewModel: viewModel, source: contentRuleSource, service: container.legadoAccessActionService
                )
            }
        }
        .hidesNavigationBarCompat()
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
        .playerFollowsSystemAppearance()
    }

    private func requestAuthLogin(reason: String) {
        let ticket = viewModel.makeAuthRecoveryTicket()
        SourceAuthRecoveryLauncher.requestLoginAndResumeOutcome(
            sourceID: viewModel.currentChapter.sourceID,
            reason: reason,
            kind: .retryAudioPlayback,
            bookID: viewModel.bookID,
            chapterID: viewModel.currentChapter.id,
            dependencies: container.sourceAuthRecoveryDependencies,
            onUnavailable: { authUnavailableMessage = $0 },
            resume: { await viewModel.retryAfterAuthentication(ticket: ticket) }
        )
    }

    private func collapsePlayback() {
        guard !didRequestExit, !viewModel.isAddingToBookshelf else { return }
        didRequestExit = true
        if !AudioBookSessionStore.shared.collapseFullPlayer(for: viewModel) {
            // Restored reader routes can still present this player inside navigation.
            dismiss()
        }
    }

    private func saveToBookshelf() {
        Task { @MainActor in
            guard !viewModel.isPersistedBookshelfEntry, !viewModel.isAddingToBookshelf else { return }
            let source = contentRuleSource
            let book = viewModel.sourceActionBookContext
            do {
                try await viewModel.addToBookshelf()
                if let source {
                    container.legadoAccessActionService.enqueueBookshelfEvent(.addBookShelf, source: source, book: book)
                }
            } catch {
                bookshelfSaveError = error.localizedDescription
            }
        }
    }

    private var topBar: some View {
        AppTopBar(
            title: "听书",
            leading: {
                Button(action: collapsePlayback) {
                    Image(systemName: "chevron.down")
                        .appChromeFont(size: 18, weight: .semibold)
                        .foregroundStyle(.primary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(AppPressableButtonStyle())
                .disabled(viewModel.isAddingToBookshelf)
                .accessibilityLabel("收起播放页")
                .accessibilityIdentifier("audio.player.collapse")
            },
            trailing: {
                if viewModel.isPersistedBookshelfEntry {
                    EmptyView()
                } else {
                    Button { saveToBookshelf() } label: {
                        Label(viewModel.isAddingToBookshelf ? "正在加入…" : "加入书架", systemImage: "plus")
                            .appChromeFont(size: 15, weight: .medium)
                            .foregroundStyle(XiangseStyle.readerAccent)
                    }
                    .disabled(viewModel.isAddingToBookshelf)
                    .accessibilityIdentifier("audio.addToBookshelf")
                }
            }
        )
    }

    private var coverPlaceholder: some View {
        AppBookCoverView(sourceID: viewModel.currentChapter.sourceID, coverURL: viewModel.bookCoverURL,
                         localPath: viewModel.bookCoverLocalPath,
                         title: viewModel.bookTitle, sourceType: "audio",
                         preset: .custom(width: 160, height: 160, cornerRadius: AppRadius.large))
            .accessibilityIdentifier("audio.cover")
            .padding(.top, AppSpacing.large)
    }

    // MARK: - 控制区（与朗读播放器共用进度条、播放键和工具行样式）

    /// 上一章 · 快退 15 秒 · 播放 · 快进 15 秒 · 下一章。外侧换章、内侧小跳，和朗读的「换章 / 换句」位置一致。
    private var controls: some View {
        HStack(spacing: 0) {
            ListeningSideButton(symbol: "backward.end.fill", size: 17, label: "上一章") { viewModel.playPrevious() }
                .disabled(!viewModel.canGoPrevious)
            ListeningSideButton(symbol: "gobackward.15", size: 22, label: "快退 15 秒") { viewModel.skip(by: -15) }
                .disabled(viewModel.duration <= 0)
            ListeningPlayButton(
                isPlaying: viewModel.isPlaying,
                isBusy: viewModel.isLoadingURL,
                isFailed: viewModel.errorMessage != nil,
                accessibilityIdentifier: "audio.player.toggle"
            ) {
                if viewModel.errorMessage != nil {
                    viewModel.retry()
                } else {
                    viewModel.togglePlayPause()
                }
            }
            .frame(maxWidth: .infinity)
            ListeningSideButton(symbol: "goforward.15", size: 22, label: "快进 15 秒") { viewModel.skip(by: 15) }
                .disabled(viewModel.duration <= 0)
            ListeningSideButton(symbol: "forward.end.fill", size: 17, label: "下一章") { viewModel.playNext() }
                .disabled(!viewModel.canGoNext)
        }
        .frame(height: 84)
    }

    /// 语速 · 定时 · 播放模式 · 片头片尾 ·（文稿）· 目录。
    private var toolbar: some View {
        HStack(spacing: 0) {
            Menu {
                ForEach(Self.speeds, id: \.self) { rate in
                    Toggle(isOn: .radio(isOn: ListeningSpeed.matches(Double(viewModel.playbackRate), rate)) {
                        viewModel.setRate(Float(rate))
                    }) {
                        Text(ListeningToolbar.speedTitle(rate))
                    }
                }
            } label: {
                ListeningToolbarItem(badge: ListeningToolbar.speedTitle(Double(viewModel.playbackRate)), title: "语速",
                                     active: abs(viewModel.playbackRate - 1) > 0.05)
            }
            .accessibilityLabel("播放速度 \(ListeningToolbar.speedTitle(Double(viewModel.playbackRate)))")

            toolbarButton(symbol: "moon.zzz",
                          title: ListeningToolbar.timerTitle(viewModel.sleepTimerOption, remaining: viewModel.sleepTimerRemainingSeconds),
                          active: viewModel.sleepTimerOption != .off) { isShowingTimerDialog = true }
                .accessibilityLabel("定时停止")
                .accessibilityIdentifier("audio.sleepTimer")

            toolbarButton(symbol: viewModel.playbackMode.icon, title: viewModel.playbackMode.rawValue,
                          active: viewModel.playbackMode != .listEndStop) { viewModel.cyclePlaybackMode() }
                .accessibilityLabel("播放模式：\(viewModel.playbackMode.rawValue)")

            skipMenu

            if contentRuleSource?.ruleContent?.subContent?.isEmpty == false {
                toolbarButton(symbol: "text.alignleft", title: "文稿", active: false) { showsTranscript = true }
                    .accessibilityIdentifier("audio.sourceTranscript")
            }

            toolbarButton(symbol: "list.bullet", title: "目录", active: false) {
                chapterListSearchText = ""
                isChapterListPresented = true
            }
            .accessibilityLabel("章节目录")
            .accessibilityIdentifier("audio.chapterList")
        }
        .frame(height: 50)
    }

    private var skipMenu: some View {
        Menu {
            Menu("跳过片头：\(Int(viewModel.skipIntroSeconds)) 秒") {
                ForEach([0, 5, 10, 15, 30, 60, 90], id: \.self) { seconds in
                    Button("\(seconds) 秒") {
                        viewModel.setSkipTimes(intro: Double(seconds), outro: viewModel.skipOutroSeconds)
                    }
                }
            }
            Menu("跳过片尾：\(Int(viewModel.skipOutroSeconds)) 秒") {
                ForEach([0, 5, 10, 15, 30, 60, 90], id: \.self) { seconds in
                    Button("\(seconds) 秒") {
                        viewModel.setSkipTimes(intro: viewModel.skipIntroSeconds, outro: Double(seconds))
                    }
                }
            }
            Button("关闭片头片尾跳过") { viewModel.setSkipTimes(intro: 0, outro: 0) }
        } label: {
            ListeningToolbarItem(symbol: "forward.end.alt", title: "片头片尾",
                                 active: viewModel.skipIntroSeconds > 0 || viewModel.skipOutroSeconds > 0)
        }
        .accessibilityLabel("跳过片头片尾")
        .accessibilityIdentifier("audio.skip")
    }

    private func toolbarButton(symbol: String, title: String, active: Bool, action: @escaping () -> Void) -> some View {
        Button {
            AppHaptics.light()
            action()
        } label: {
            ListeningToolbarItem(symbol: symbol, title: title, active: active)
        }
        .buttonStyle(.plain)
    }

    /// 有声书没有「当前句」，不提供「播完当前句」。
    private static let timerOptions: [(option: ReadAloudSleepTimerOption, title: String)] = [
        (.minutes15, "15 分钟"),
        (.minutes30, "30 分钟"),
        (.minutes60, "60 分钟"),
        (.endOfChapter, "播完本章"),
        (.off, "关闭定时"),
    ]

    private var chapterListSheet: some View {
        AudioBookChapterListSheet(
            viewModel: viewModel,
            isPresented: $isChapterListPresented,
            isReversed: $isChapterListReversed,
            searchText: $chapterListSearchText
        )
    }
}

struct AudioBookChapterListSheet: View {
    @ObservedObject var viewModel: AudioBookPlayerViewModel
    @Binding var isPresented: Bool
    @Binding var isReversed: Bool
    @Binding var searchText: String

    var body: some View {
        CatalogPageView(
            chapters: viewModel.chapters,
            currentChapterID: viewModel.resolvedCurrentChapterID,
            cachedChapterIDs: [],
            bookmarks: [],
            showsBookmarks: false,
            isLoading: viewModel.isLoadingChapters && viewModel.chapters.count <= 1,
            errorMessage: nil,
            isReversed: $isReversed,
            selectedSegment: .constant(0),
            searchText: $searchText,
            onClose: { isPresented = false },
            onSelectChapter: { chapter in
                guard !chapter.isVolume else { return }
                viewModel.selectChapter(chapter)
                isPresented = false
            },
            onSelectBookmark: { _ in },
            onRefresh: viewModel.hasChapterListLoader ? {
                Task { await viewModel.reloadChapterList() }
            } : nil,
            onSwitchSource: nil,
            accent: XiangseStyle.readerAccent
        )
        .task {
            if viewModel.chapters.count <= 1, viewModel.hasChapterListLoader, !viewModel.isLoadingChapters {
                await viewModel.reloadChapterList()
            }
        }
        .accessibilityIdentifier("audio.chapterList.sheet")
    }
}
