import CarPlay
import Combine
import UIKit

@MainActor
final class CarPlaySceneDelegate: UIResponder, CPTemplateApplicationSceneDelegate, CPNowPlayingTemplateObserver {
    static weak var container: DependencyContainer?

    private let readAloud = ReadAloudSessionStore.shared
    private let audioBooks = AudioBookSessionStore.shared
    private let ownership = PlaybackOwnership.shared
    private weak var interfaceController: CPInterfaceController?
    private var home: CPListTemplate?
    private var shelf: CarPlayListeningLibrary.Shelf?
    private var audioShelf: [BookshelfItemViewData] = []
    private var shelfReadFailed = false
    private var subscriptions: Set<AnyCancellable> = []
    private var audioBookSubscriptions: Set<AnyCancellable> = []
    private var shelfTask: Task<Void, Never>?
    private var startTask: Task<Void, Never>?
    private var pendingBookID: String?
    private weak var pendingAudioBook: AudioBookPlayerViewModel?
    private var isPushingPlayer = false
    private var hasSetRoot = false

    private var library: CarPlayListeningLibrary? {
        Self.container.map {
            CarPlayListeningLibrary(library: $0.localBookLibrary, progress: $0.readAloudProgressRepository,
                                    readAloud: readAloud, premiumGate: $0.premiumGate)
        }
    }

    func templateApplicationScene(_ scene: CPTemplateApplicationScene, didConnect controller: CPInterfaceController) {
        interfaceController = controller
        ownership.setCarPlayConnected(true, interface: controller)
        let template = CPListTemplate(title: String(localized: "听书"), sections: [
            CPListSection(items: [statusRow(String(localized: "正在读取书架…"))])
        ])
        home = template
        CPNowPlayingTemplate.shared.add(self)
        observePlayback()
        controller.setRootTemplate(template, animated: false) { [weak self, weak controller] success, _ in
            guard let self, self.interfaceController === controller, success else { return }
            self.hasSetRoot = true
            self.updateHome()
            self.updateNowPlaying()
            if self.playingOnPhone { self.showNowPlaying() }
        }
        reloadShelf()
    }

    func templateApplicationScene(
        _ scene: CPTemplateApplicationScene,
        didDisconnectInterfaceController controller: CPInterfaceController
    ) {
        ownership.setCarPlayConnected(false, interface: controller)
        guard interfaceController === controller else { return }
        shelfTask?.cancel()
        cancelPendingStart()
        if !ownership.isCarPlayConnected {
            if let player = currentAudioBook {
                player.pause()
            } else if hasReadAloud && (readAloud.isPlaying || readAloud.phase == .preparing) {
                readAloud.pause()
            }
        }
        subscriptions.removeAll()
        audioBookSubscriptions.removeAll()
        CPNowPlayingTemplate.shared.remove(self)
        interfaceController = nil
        home = nil
        hasSetRoot = false
        isPushingPlayer = false
        let audioBook = audioBooks.activeViewModel
        Task { [readAloud] in
            await readAloud.flushReadAloudProgress()
            await audioBook?.saveProgress()
        }
    }

    func sceneDidBecomeActive(_ scene: UIScene) {
        reloadShelf()
    }

    private var currentAudioBook: AudioBookPlayerViewModel? {
        guard ownership.current?.kind == .audioBook,
              let player = audioBooks.activeViewModel, !player.hasLeftSession else { return nil }
        return player
    }

    private var hasReadAloud: Bool {
        guard ownership.current?.kind != .video, currentAudioBook == nil else { return false }
        return !readAloud.bookTitle.isEmpty && readAloud.phase != .idle && readAloud.phase != .ended
    }

    private var playingOnPhone: Bool {
        currentAudioBook?.isPlaying ?? (hasReadAloud && readAloud.isPlaying)
    }

    private func reloadShelf() {
        guard interfaceController != nil else { return }
        shelfTask?.cancel()
        guard let library, let container = Self.container else {
            shelfReadFailed = true
            updateHome()
            return
        }
        shelfTask = Task { [weak self] in
            do {
                let loaded = try await library.load()
                guard let self, !Task.isCancelled else { return }
                self.shelf = loaded
                self.shelfReadFailed = false
                self.updateHome()
            } catch {
                guard let self, !Task.isCancelled else { return }
                self.shelfReadFailed = true
                self.updateHome()
            }
            // Load local recordings and text first, then enrich the streaming audiobook shelf from disk.
            guard !Task.isCancelled,
                  let books = try? await container.fetchBookshelfUseCase.execute(limit: 100),
                  let self, !Task.isCancelled else { return }
            self.audioShelf = books.filter { item in
                item.resolvedReadingDestinationKind().isAudio
            }
            self.updateHome()
        }
    }

    private func observePlayback() {
        readAloud.$phase.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in
            self?.playbackChanged()
        }.store(in: &subscriptions)
        readAloud.$currentChapterTitle.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in
            self?.playbackChanged()
        }.store(in: &subscriptions)
        audioBooks.$activeViewModel.receive(on: RunLoop.main).sink { [weak self] player in
            self?.observeAudioBook(player)
            self?.playbackChanged()
        }.store(in: &subscriptions)
    }

    private func observeAudioBook(_ player: AudioBookPlayerViewModel?) {
        audioBookSubscriptions.removeAll()
        guard let player else { return }
        player.$isPlaying.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in
            self?.playbackChanged()
        }.store(in: &audioBookSubscriptions)
        player.$currentChapter.receive(on: RunLoop.main).sink { [weak self] _ in
            self?.playbackChanged()
        }.store(in: &audioBookSubscriptions)
        player.$errorMessage.removeDuplicates().receive(on: RunLoop.main).sink { [weak self] _ in
            self?.playbackChanged()
        }.store(in: &audioBookSubscriptions)
    }

    private func playbackChanged() {
        guard hasSetRoot else { return }
        updateNowPlaying()
        updateHome()
        if let player = pendingAudioBook {
            if player.isPlaying {
                pendingAudioBook = nil
                showNowPlaying()
            } else if player.errorMessage != nil {
                pendingAudioBook = nil
                showPlaybackFailure()
            }
        }
        guard let pendingBookID, readAloud.readAloudBookID == pendingBookID else { return }
        if readAloud.phase == .playing || readAloud.phase == .paused {
            self.pendingBookID = nil
            showNowPlaying()
        } else if readAloud.phase.isFailed {
            self.pendingBookID = nil
            let canUseSystemVoice = LocalBookReadAloudSource.isLocalBookID(pendingBookID) && readAloud.activeProfile.kind != .system
            showPlaybackFailure(systemVoiceBookID: canUseSystemVoice ? pendingBookID : nil)
        }
    }

    private func updateHome() {
        guard let home else { return }
        let available = max(1, CPListTemplate.maximumItemCount)
        var sections: [CPListSection] = []
        var remaining = available
        var usedBookIDs: Set<String> = []
        if let player = currentAudioBook {
            let row = CPListItem(text: String(localized: "继续听"), detailText: "\(player.bookTitle) · \(player.currentChapter.title)")
            row.handler = { [weak self, weak player] _, completion in
                if let player, !player.isPlaying { player.resume() }
                self?.showNowPlaying()
                completion()
            }
            sections.append(CPListSection(items: [row]))
            remaining -= 1
        } else if hasReadAloud {
            let row = CPListItem(text: String(localized: "继续听"), detailText: "\(readAloud.bookTitle) · \(readAloud.currentChapterTitle)")
            row.handler = { [weak self] _, completion in
                self?.continueReadAloud()
                completion()
            }
            if let id = readAloud.readAloudBookID { usedBookIDs.insert(id) }
            sections.append(CPListSection(items: [row]))
            remaining -= 1
        } else if let first = shelf?.recent.first {
            sections.append(CPListSection(items: [bookRow(first, title: String(localized: "继续听"))]))
            usedBookIDs.insert(first.id)
            remaining -= 1
        }

        if let shelf, remaining > 0 {
            let recent = shelf.recent.filter { !usedBookIDs.contains($0.id) }.prefix(min(remaining, 5))
            if !recent.isEmpty {
                sections.append(CPListSection(items: recent.map { bookRow($0) },
                                              header: String(localized: "最近听过"), sectionIndexTitle: nil))
                usedBookIDs.formUnion(recent.map(\.id))
                remaining -= recent.count
            }
        }
        if remaining > 0 {
            let audio = audioShelf.filter { $0.bookID != currentAudioBook?.bookID }.prefix(min(remaining, 5))
            if !audio.isEmpty {
                sections.append(CPListSection(items: audio.map(audioBookRow),
                                              header: String(localized: "有声书"), sectionIndexTitle: nil))
                remaining -= audio.count
            }
        }
        if let shelf, remaining > 0 {
            let local = shelf.local.filter { !usedBookIDs.contains($0.id) }.prefix(min(remaining, 20))
            if !local.isEmpty {
                sections.append(CPListSection(items: local.map { bookRow($0) },
                                              header: String(localized: "本地书籍"), sectionIndexTitle: nil))
            }
        }
        if sections.isEmpty {
            let message: String
            if shelfReadFailed {
                message = String(localized: "书架暂时无法读取")
            } else if shelf == nil {
                message = String(localized: "正在读取书架…")
            } else {
                message = String(localized: "暂无可听的本地书籍")
            }
            sections = [CPListSection(items: [statusRow(message)])]
        }
        home.updateSections(Array(sections.prefix(max(1, CPListTemplate.maximumSectionCount))))
    }

    private func statusRow(_ title: String) -> CPListItem {
        let row = CPListItem(text: title, detailText: nil)
        row.isEnabled = false
        return row
    }

    private func bookRow(_ book: CarPlayListeningLibrary.Book, title: String? = nil) -> CPListItem {
        let subtitle = book.progress?.chapterTitle ?? book.publication.author
        let detail = title == nil ? subtitle : [book.publication.title, subtitle].filter { !$0.isEmpty }.joined(separator: " · ")
        let row = CPListItem(text: title ?? book.publication.title, detailText: detail.isEmpty ? nil : detail)
        row.handler = { [weak self] _, completion in
            guard let self else { completion(); return }
            self.playLocalBook(book.id, completion: completion)
        }
        return row
    }

    private func playLocalBook(_ bookID: String, usingSystemVoice: Bool = false, completion: @escaping () -> Void) {
        guard let library else { completion(); return }
        cancelPendingStart()
        startTask = Task { [weak self] in
            defer { completion() }
            guard let self else { return }
            do {
                try await library.play(bookID, usingSystemVoice: usingSystemVoice)
                try Task.checkCancellation()
                self.pendingBookID = bookID
                self.playbackChanged()
            } catch is CancellationError {
                return
            } catch {
                self.showPlaybackFailure()
            }
        }
    }

    private func audioBookRow(_ item: BookshelfItemViewData) -> CPListItem {
        let row = CPListItem(text: item.title, detailText: item.chapterTitle)
        row.handler = { [weak self] _, completion in
            guard let self, let container = Self.container else { completion(); return }
            self.cancelPendingStart()
            self.startTask = Task { [weak self] in
                defer { completion() }
                guard let self else { return }
                var selection = item
                selection.cachedChapters = await container.fetchBookshelfUseCase.cachedChapters(for: item)
                guard !Task.isCancelled, self.interfaceController != nil else { return }
                let candidate = container.makeBookshelfViewModel().makeAudioPlayerViewModel(for: selection)
                let player = self.audioBooks.resolveSession(with: candidate)
                self.pendingAudioBook = player
                if player === candidate {
                    await player.start()
                } else if !player.isPlaying {
                    player.resume()
                }
                guard !Task.isCancelled else { return }
                self.playbackChanged()
            }
        }
        return row
    }

    private func cancelPendingStart() {
        startTask?.cancel()
        if let pendingBookID, readAloud.readAloudBookID == pendingBookID, readAloud.phase == .preparing {
            readAloud.pause()
        }
        if let pendingAudioBook, !pendingAudioBook.isPlaying { pendingAudioBook.pause() }
        pendingBookID = nil
        pendingAudioBook = nil
    }

    private func continueReadAloud() {
        pendingBookID = readAloud.readAloudBookID
        if !readAloud.isPlaying { readAloud.resume() }
        if pendingBookID == nil { showNowPlaying() }
        playbackChanged()
    }

    private func showNowPlaying() {
        guard hasSetRoot, let controller = interfaceController, !isPushingPlayer else { return }
        let template = CPNowPlayingTemplate.shared
        guard controller.topTemplate !== template else { return }
        isPushingPlayer = true
        controller.pushTemplate(template, animated: true) { [weak self, weak controller] _, _ in
            guard self?.interfaceController === controller else { return }
            self?.isPushingPlayer = false
        }
    }

    private func updateNowPlaying() {
        let player = CPNowPlayingTemplate.shared
        let audioBook = currentAudioBook
        player.upNextTitle = String(localized: "章节")
        player.isUpNextButtonEnabled = audioBook?.chapters.isEmpty == false || (hasReadAloud && !readAloud.availableChapterList.isEmpty)
        guard audioBook != nil || hasReadAloud else {
            player.updateNowPlayingButtons([])
            return
        }
        let speed = CPNowPlayingPlaybackRateButton { [weak self] _ in self?.cycleSpeed() }
        player.updateNowPlayingButtons([
            skipButton(symbol: "gobackward.15", seconds: -15),
            speed,
            skipButton(symbol: "goforward.30", seconds: 30)
        ].compactMap { $0 })
    }

    private func skipButton(symbol: String, seconds: TimeInterval) -> CPNowPlayingButton? {
        guard let image = UIImage(systemName: symbol) else { return nil }
        return CPNowPlayingImageButton(image: image) { [weak self] _ in
            guard let self else { return }
            if let audioBook = self.currentAudioBook {
                audioBook.skip(by: seconds)
            } else if self.hasReadAloud {
                self.readAloud.seek(by: seconds)
            }
        }
    }

    private func cycleSpeed() {
        let rate = currentAudioBook?.playbackRate ?? readAloud.playbackRate
        let index = (ListeningSpeed.nearestIndex(to: Double(rate)) + 1) % ListeningSpeed.presets.count
        let next = Float(ListeningSpeed.presets[index])
        if let audioBook = currentAudioBook {
            audioBook.playbackRate = next
        } else if hasReadAloud {
            readAloud.setPlaybackRate(next)
        }
    }

    nonisolated func nowPlayingTemplateUpNextButtonTapped(_ template: CPNowPlayingTemplate) {
        Task { @MainActor [weak self] in self?.showChapterList() }
    }

    private func showChapterList() {
        if let audioBook = currentAudioBook {
            let chapters = audioBook.chapters.filter { !$0.isVolume }
            let position = chapters.firstIndex(where: { $0.id == audioBook.currentChapter.id }) ?? 0
            showChapters(chapters.map(\.title), current: position) { [weak audioBook] index in
                audioBook?.selectChapter(chapters[index])
            }
        } else if hasReadAloud {
            let chapters = readAloud.availableChapterList
            let position = chapters.firstIndex(where: { $0.index == readAloud.currentChapterIndex }) ?? 0
            showChapters(chapters.map(\.title), current: position) { [weak readAloud] index in
                readAloud?.jumpToChapter(index: chapters[index].index)
            }
        }
    }

    private func showChapters(_ titles: [String], current: Int, select: @escaping (Int) -> Void) {
        guard let controller = interfaceController, !titles.isEmpty else { return }
        let count = min(titles.count, max(1, CPListTemplate.maximumItemCount), 25)
        let first = max(0, min(current - count / 3, titles.count - count))
        let items = (first..<(first + count)).map { index in
            let detail: String?
            switch index - current {
            case -1: detail = String(localized: "上一章")
            case 0: detail = String(localized: "当前章节")
            case 1: detail = String(localized: "下一章")
            default: detail = nil
            }
            let item = CPListItem(text: titles[index], detailText: detail)
            item.handler = { [weak controller] _, completion in
                select(index)
                controller?.popTemplate(animated: true, completion: nil)
                completion()
            }
            return item
        }
        let list = CPListTemplate(title: String(localized: "章节"), sections: [CPListSection(items: items)])
        controller.pushTemplate(list, animated: true, completion: nil)
    }

    private func showPlaybackFailure(systemVoiceBookID: String? = nil) {
        guard let controller = interfaceController, controller.presentedTemplate == nil else { return }
        var actions: [CPAlertAction] = []
        if let systemVoiceBookID {
            actions.append(CPAlertAction(title: String(localized: "用系统语音继续"), style: .default) { [weak self] _ in
                self?.playLocalBook(systemVoiceBookID, usingSystemVoice: true, completion: {})
            })
        }
        actions.append(CPAlertAction(title: String(localized: "好"), style: .cancel) { _ in })
        let alert = CPAlertTemplate(titleVariants: [String(localized: "这本书暂时无法播放")], actions: actions)
        controller.presentTemplate(alert, animated: true, completion: nil)
    }
}
