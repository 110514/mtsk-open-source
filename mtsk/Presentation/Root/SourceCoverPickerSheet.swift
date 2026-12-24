//
//  SourceCoverPickerSheet.swift
//  mtsk
//
//  书架跨源选封面板：流式搜索其他启用书源、过滤空链与「暂无封面」占位图，并验证下载后应用到书籍自定义封面。
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

#if canImport(UIKit)
@MainActor
final class SourceCoverPickerViewModel: ObservableObject {
    enum PreviewState {
        case loading
        case loaded(UIImage)
        case rejected

        var loadedImage: UIImage? {
            if case .loaded(let image) = self { return image }
            return nil
        }

        var isRejected: Bool {
            if case .rejected = self { return true }
            return false
        }
    }

    @Published var keyword: String
    @Published var includeDifferentAuthor: Bool {
        didSet {
            guard includeDifferentAuthor != oldValue else { return }
            recomputeCandidates()
        }
    }

    @Published private(set) var candidates: [BookCoverCandidate] = []
    @Published private(set) var previewStates: [String: PreviewState] = [:]
    @Published private(set) var isSearching = false
    @Published private(set) var completedSources = 0
    @Published private(set) var totalSources = 0
    @Published private(set) var searchErrorMessage: String?
    @Published private(set) var applyingCandidateID: String?
    @Published private(set) var selectionErrorMessage: String?

    var visibleCandidates: [BookCoverCandidate] {
        guard requiresCover else { return candidates }
        return candidates.filter { previewStates[$0.id]?.isRejected != true }
    }

    var rejectedCount: Int {
        guard requiresCover else { return 0 }
        return candidates.reduce(into: 0) { count, candidate in
            if previewStates[candidate.id]?.isRejected == true { count += 1 }
        }
    }

    var isApplying: Bool { applyingCandidateID != nil }

    var searchStatusText: String {
        let unit = requiresCover ? String(localized: "个封面") : String(localized: "条结果")
        let emptyLabel = requiresCover ? String(localized: "暂无可用封面") : String(localized: "暂无匹配结果")
        let readySuffix = requiresCover ? String(localized: "可选封面（点击即可应用）") : String(localized: "可选结果（点击即可匹配）")
        if isSearching {
            guard totalSources > 0 else { return String(localized: "正在搜索可用书源…") }
            return String(localized: "已搜索 \(completedSources)/\(totalSources) 个书源 · 找到 \(visibleCandidates.count) \(unit)")
        }
        if visibleCandidates.isEmpty {
            return totalSources > 0
                ? String(localized: "已搜索 \(completedSources)/\(totalSources) 个书源 · \(emptyLabel)")
                : emptyLabel
        }
        return String(localized: "共 \(visibleCandidates.count) \(requiresCover ? String(localized: "个") : String(localized: "条"))\(readySuffix)")
    }

    let requiresCover: Bool
    private let author: String?
    private let currentSourceID: String
    private let currentCoverURL: String?
    private let preferredSourceType: String?
    private let useCase: SearchBookCoversUseCase

    private var submittedKeyword = ""
    private var rawItems: [SearchBookItem] = []
    private var responseTimes: [String: Int] = [:]
    private var searchGeneration: UInt64 = 0
    private var searchTask: Task<Void, Never>?
    private var selectionTask: Task<Void, Never>?

    init(
        initialTitle: String,
        author: String?,
        currentSourceID: String,
        currentCoverURL: String?,
        preferredSourceType: String?,
        useCase: SearchBookCoversUseCase,
        requiresCover: Bool = true
    ) {
        self.keyword = initialTitle
        self.author = author
        self.currentSourceID = currentSourceID
        self.currentCoverURL = currentCoverURL
        self.preferredSourceType = preferredSourceType
        self.useCase = useCase
        self.requiresCover = requiresCover
        self.includeDifferentAuthor = SearchBookCoversUseCase.defaultIncludeDifferentAuthor(
            author: author,
            sourceType: preferredSourceType
        )
    }

    func startSearch() {
        searchTask?.cancel()
        searchGeneration &+= 1
        let generation = searchGeneration
        let query = keyword.trimmingCharacters(in: .whitespacesAndNewlines)

        searchErrorMessage = nil
        selectionErrorMessage = nil

        guard !query.isEmpty else {
            isSearching = false
            searchErrorMessage = SearchBookCoverError.emptyKeyword.localizedDescription
            return
        }

        submittedKeyword = query
        rawItems = []
        responseTimes = [:]
        candidates = []
        previewStates = [:]
        completedSources = 0
        totalSources = 0
        isSearching = true

        searchTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                let finalUpdate = try await self.useCase.searchCandidates(
                    keyword: query,
                    currentSourceID: self.currentSourceID
                ) { [weak self] update in
                    await MainActor.run {
                        guard let self, self.searchGeneration == generation else { return }
                        self.applySearchUpdate(update)
                    }
                }
                guard self.searchGeneration == generation, !Task.isCancelled else { return }
                self.applySearchUpdate(finalUpdate)
                self.isSearching = false
            } catch is CancellationError {
                guard self.searchGeneration == generation else { return }
                self.isSearching = false
            } catch {
                guard self.searchGeneration == generation else { return }
                self.isSearching = false
                self.searchErrorMessage = error.localizedDescription
            }
        }
    }

    func stopSearch() {
        searchTask?.cancel()
        searchTask = nil
        isSearching = false
    }

    func cancelAll() {
        searchGeneration &+= 1
        searchTask?.cancel()
        searchTask = nil
        selectionTask?.cancel()
        selectionTask = nil
        isSearching = false
        applyingCandidateID = nil
    }

    func ensurePreviewLoaded(for candidate: BookCoverCandidate, targetSize: CGSize, scale: CGFloat) async {
        guard !candidate.rawCoverURL.isEmpty else { return }
        switch previewStates[candidate.id] {
        case .loaded, .rejected:
            return
        case .loading, .none:
            previewStates[candidate.id] = .loading
        }

        let generation = searchGeneration
        let image = await useCase.loadPreviewImage(for: candidate, targetSize: targetSize, scale: scale)
        guard searchGeneration == generation else { return }
        if Task.isCancelled {
            // 仅因滑出可视区取消时保留未加载状态，避免把正常封面误标为无效。
            if case .loading = previewStates[candidate.id] {
                previewStates.removeValue(forKey: candidate.id)
            }
            return
        }
        if let image {
            previewStates[candidate.id] = .loaded(image)
        } else {
            previewStates[candidate.id] = .rejected
        }
    }

    private func runSelection(
        for candidate: BookCoverCandidate,
        work: @escaping @MainActor () async throws -> Void,
        onComplete: @escaping @MainActor () -> Void
    ) {
        guard applyingCandidateID == nil else { return }
        stopSearch()
        applyingCandidateID = candidate.id
        selectionErrorMessage = nil

        selectionTask = Task { @MainActor [weak self] in
            guard let self else { return }
            defer {
                self.applyingCandidateID = nil
                self.selectionTask = nil
            }
            do {
                try await work()
                onComplete()
            } catch is CancellationError {
                return
            } catch {
                self.selectionErrorMessage = error.localizedDescription
            }
        }
    }

    func select(
        _ candidate: BookCoverCandidate,
        onSelectCover: @escaping @MainActor (Data) async throws -> Void,
        onComplete: @escaping @MainActor () -> Void
    ) {
        runSelection(for: candidate, work: { [weak self] in
            guard let self else { return }
            let data = try await self.useCase.downloadValidatedCoverData(for: candidate)
            try Task.checkCancellation()
            try await onSelectCover(data)
        }, onComplete: onComplete)
    }

    func selectLocalInfo(
        _ candidate: BookCoverCandidate,
        replaceCover: Bool,
        onApply: @escaping @MainActor (Data?, SearchBookItem, Bool) async throws -> Void,
        onComplete: @escaping @MainActor () -> Void
    ) {
        runSelection(for: candidate, work: { [weak self] in
            guard let self else { return }
            let coverData: Data?
            let coverKeptUnchanged: Bool
            if replaceCover {
                if candidate.rawCoverURL.isEmpty {
                    coverData = nil
                    coverKeptUnchanged = true
                } else {
                    do {
                        coverData = try await self.useCase.downloadValidatedCoverData(for: candidate)
                        coverKeptUnchanged = false
                    } catch is CancellationError {
                        throw CancellationError()
                    } catch {
                        coverData = nil
                        coverKeptUnchanged = true
                    }
                }
            } else {
                coverData = nil
                coverKeptUnchanged = false
            }
            try Task.checkCancellation()
            try await onApply(coverData, candidate.item, coverKeptUnchanged)
        }, onComplete: onComplete)
    }

    func recomputeCandidates() {
        guard !submittedKeyword.isEmpty else { return }
        candidates = SearchBookCoversUseCase.makeCoverCandidates(
            from: rawItems,
            preferredTitle: submittedKeyword,
            preferredAuthor: author,
            preferredSourceType: preferredSourceType,
            currentSourceID: currentSourceID,
            currentCoverURL: currentCoverURL,
            includeDifferentAuthor: includeDifferentAuthor,
            requiresCover: requiresCover,
            responseTimes: responseTimes
        )
    }

    private func applySearchUpdate(_ update: CoverCandidateSearchUpdate) {
        rawItems = update.rawItems
        responseTimes = update.responseTimes
        completedSources = update.progress.completedSources
        totalSources = update.progress.totalSources
        recomputeCandidates()
    }
}

struct SourceCoverPickerSheet: View {
    enum Mode: Identifiable, Equatable {
        case cover
        case localInfo

        var id: Self { self }
    }

    @Environment(\.dismiss) private var dismiss
    @Environment(\.displayScale) private var displayScale
    @StateObject private var viewModel: SourceCoverPickerViewModel
    @State private var matchInfo = true
    @State private var replaceCover: Bool
    private let mode: Mode
    private let onMatchLocal: (@MainActor (Data?, SearchBookItem, Bool) async throws -> Void)?
    let onSelectCover: @MainActor (Data) async throws -> Void

    private var gridColumns: [GridItem] {
        [GridItem(.adaptive(minimum: 98, maximum: 132), spacing: 12, alignment: .top)]
    }

    init(
        initialTitle: String,
        author: String?,
        currentSourceID: String,
        currentCoverURL: String?,
        preferredSourceType: String?,
        useCase: SearchBookCoversUseCase,
        mode: Mode = .cover,
        initialReplaceCover: Bool = false,
        onMatchLocal: (@MainActor (Data?, SearchBookItem, Bool) async throws -> Void)? = nil,
        onSelectCover: @escaping @MainActor (Data) async throws -> Void
    ) {
        _viewModel = StateObject(
            wrappedValue: SourceCoverPickerViewModel(
                initialTitle: initialTitle,
                author: author,
                currentSourceID: currentSourceID,
                currentCoverURL: currentCoverURL,
                preferredSourceType: preferredSourceType,
                useCase: useCase,
                requiresCover: mode == .cover
            )
        )
        _replaceCover = State(initialValue: initialReplaceCover)
        self.mode = mode
        self.onMatchLocal = onMatchLocal
        self.onSelectCover = onSelectCover
    }

    var body: some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                headerControls
                    .disabled(viewModel.isApplying)
                    .padding(.horizontal, AppSpacing.standard)
                    .padding(.top, 10)
                    .padding(.bottom, 8)

                Divider()

                ScrollView {
                    if let error = viewModel.selectionErrorMessage ?? viewModel.searchErrorMessage {
                        errorBanner(error)
                            .padding(.horizontal, AppSpacing.standard)
                            .padding(.top, 12)
                    }

                    if viewModel.visibleCandidates.isEmpty {
                        if !viewModel.isSearching {
                            emptyState
                                .padding(.horizontal, AppSpacing.standard)
                                .padding(.top, 48)
                        } else {
                            ProgressView(mode == .localInfo ? "正在搜索其他书源…" : "正在搜索其他书源封面…")
                                .padding(.top, 56)
                        }
                    } else if mode == .localInfo {
                        LazyVStack(spacing: 10) {
                            ForEach(viewModel.visibleCandidates) { candidate in
                                localInfoRow(candidate)
                                    .task(id: candidate.id) {
                                        guard !candidate.rawCoverURL.isEmpty else { return }
                                        await viewModel.ensurePreviewLoaded(
                                            for: candidate,
                                            targetSize: CGSize(width: 96, height: 128),
                                            scale: displayScale
                                        )
                                    }
                            }
                        }
                        .padding(.horizontal, AppSpacing.standard)
                        .padding(.vertical, 14)
                    } else {
                        LazyVGrid(columns: gridColumns, spacing: 14) {
                            ForEach(viewModel.visibleCandidates) { candidate in
                                candidateCard(candidate)
                                    .task(id: candidate.id) {
                                        await viewModel.ensurePreviewLoaded(
                                            for: candidate,
                                            targetSize: CGSize(width: 120, height: 160),
                                            scale: displayScale
                                        )
                                    }
                            }
                        }
                        .padding(.horizontal, AppSpacing.standard)
                        .padding(.vertical, 14)
                    }
                }
            }
            .inkScrollBackground()
            .navigationTitle(mode == .localInfo ? "从书源匹配信息" : "从书源选择封面")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        viewModel.cancelAll()
                        dismiss()
                    }
                    .disabled(viewModel.isApplying)
                }
            }
        }
        .interactiveDismissDisabled(viewModel.isApplying)
        .onAppear {
            if !viewModel.isSearching && viewModel.candidates.isEmpty && viewModel.searchErrorMessage == nil {
                viewModel.startSearch()
            }
        }
        .onDisappear {
            viewModel.cancelAll()
        }
    }

    private var headerControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    TextField("输入书名搜索", text: $viewModel.keyword)
                        .submitLabel(.search)
                        .onSubmit { viewModel.startSearch() }
                        .accessibilityIdentifier("bookshelf.coverPicker.keyword")
                    if !viewModel.keyword.isEmpty {
                        Button {
                            viewModel.keyword = ""
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color(.secondarySystemBackground))
                )

                Button(viewModel.isSearching ? "停止" : "搜索") {
                    if viewModel.isSearching {
                        viewModel.stopSearch()
                    } else {
                        viewModel.startSearch()
                    }
                }
                .buttonStyle(.bordered)
                .disabled(!viewModel.isSearching && viewModel.keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("bookshelf.coverPicker.searchAction")
            }

            Toggle("包含不同作者", isOn: $viewModel.includeDifferentAuthor)
                .font(.subheadline)
                .accessibilityIdentifier("bookshelf.coverPicker.includeDifferentAuthor")

            if mode == .localInfo {
                Toggle("同时替换封面", isOn: $replaceCover)
                    .font(.subheadline)
                    .accessibilityHint("开启后若书源提供有效封面将一并替换")
                    .accessibilityIdentifier("bookshelf.infoPicker.replaceCover")
            } else if onMatchLocal != nil {
                Toggle("匹配信息", isOn: $matchInfo)
                    .font(.subheadline)
                    .accessibilityHint("选择封面时同时更新书名、作者、标签和简介")
                    .accessibilityIdentifier("bookshelf.coverPicker.matchInfo")
            }

            HStack(spacing: 6) {
                if viewModel.isSearching {
                    ProgressView()
                        .scaleEffect(0.78)
                }
                Text(viewModel.searchStatusText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Spacer()
                if viewModel.rejectedCount > 0 {
                    Text("已过滤 \(viewModel.rejectedCount) 个占位/失效图")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    @ViewBuilder
    private func candidateCard(_ candidate: BookCoverCandidate) -> some View {
        let state = viewModel.previewStates[candidate.id]
        let loadedImage = state?.loadedImage
        let isApplyingThis = viewModel.applyingCandidateID == candidate.id

        Button {
            guard loadedImage != nil else { return }
            viewModel.select(
                candidate,
                onSelectCover: { [matchInfo] data in
                    if matchInfo, let onMatchLocal {
                        try await onMatchLocal(data, candidate.item, false)
                    } else {
                        try await onSelectCover(data)
                    }
                },
                onComplete: { dismiss() }
            )
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(.secondarySystemBackground))
                    if let loadedImage {
                        Image(uiImage: loadedImage)
                            .resizable()
                            .scaledToFill()
                    } else {
                        ProgressView()
                    }
                    if isApplyingThis {
                        Color.black.opacity(0.35)
                        ProgressView()
                            .tint(.white)
                    }
                }
                .aspectRatio(0.75, contentMode: .fit)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color(.separator).opacity(0.4), lineWidth: 0.5)
                )

                Text(candidate.sourceName)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(candidateSubtitle(candidate))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .buttonStyle(.plain)
        .disabled(loadedImage == nil || viewModel.isApplying)
        .accessibilityIdentifier("bookshelf.coverPicker.candidate.\(candidate.sourceID)")
    }

    private func candidateSubtitle(_ candidate: BookCoverCandidate) -> String {
        if let author = candidate.author, !author.isEmpty {
            return "\(candidate.bookName) · \(author)"
        }
        return candidate.bookName
    }

    private func errorBanner(_ text: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
            Text(text)
                .font(.footnote)
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.12))
        )
    }

    @ViewBuilder
    private func localInfoRow(_ candidate: BookCoverCandidate) -> some View {
        let state = viewModel.previewStates[candidate.id]
        let loadedImage = state?.loadedImage
        let isApplyingThis = viewModel.applyingCandidateID == candidate.id
        let introPreview = candidate.item.desc?.trimmingCharacters(in: .whitespacesAndNewlines)

        Button {
            guard let onMatchLocal else { return }
            viewModel.selectLocalInfo(
                candidate,
                replaceCover: replaceCover,
                onApply: onMatchLocal,
                onComplete: { dismiss() }
            )
        } label: {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(Color(.secondarySystemBackground))
                    if let loadedImage {
                        Image(uiImage: loadedImage)
                            .resizable()
                            .scaledToFill()
                    } else if candidate.rawCoverURL.isEmpty || state?.isRejected == true {
                        Image(systemName: "book.closed")
                            .font(.system(size: 18))
                            .foregroundStyle(.tertiary)
                    } else {
                        ProgressView()
                            .scaleEffect(0.75)
                    }
                }
                .frame(width: 48, height: 64)
                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color(.separator).opacity(0.4), lineWidth: 0.5)
                )

                VStack(alignment: .leading, spacing: 4) {
                    Text(candidate.bookName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    Text(localInfoMeta(candidate))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)

                    Text((introPreview?.isEmpty == false ? introPreview : nil) ?? String(localized: "点击后拉取该书源详情以匹配简介"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                }

                Spacer(minLength: 0)

                if isApplyingThis {
                    ProgressView()
                        .padding(.top, 4)
                }
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
            )
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(viewModel.isApplying)
        .accessibilityIdentifier("bookshelf.infoPicker.candidate.\(candidate.sourceID)")
    }

    private func localInfoMeta(_ candidate: BookCoverCandidate) -> String {
        if let author = candidate.author, !author.isEmpty {
            return "\(author) · \(candidate.sourceName)"
        }
        return candidate.sourceName
    }

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: mode == .localInfo ? "text.magnifyingglass" : "photo.on.rectangle.angled")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text(mode == .localInfo ? "未找到其他书源的匹配书籍" : "未找到其他书源的有效封面")
                .font(.headline)
            Text(mode == .localInfo
                 ? "可尝试修改书名、去掉副标题，或开启「包含不同作者」后重新搜索。"
                 : (viewModel.rejectedCount > 0
                    ? "找到的候选封面均无法加载或为「暂无封面」占位图，可尝试修改书名或开启「包含不同作者」后重新搜索。"
                    : "可尝试去掉副标题等关键词，或开启「包含不同作者」后重新搜索。"))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
            Button("重新搜索") {
                viewModel.startSearch()
            }
            .buttonStyle(.borderedProminent)
            .disabled(viewModel.keyword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .frame(maxWidth: .infinity)
    }
}
#endif
