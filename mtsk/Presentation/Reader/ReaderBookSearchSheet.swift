import SwiftUI

struct ReaderBookSearchMatch: Identifiable {
    let chapter: ChapterItem
    let excerpt: String
    let utf16Offset: Int?
    var id: String { chapter.id }

    init(chapter: ChapterItem, excerpt: String, utf16Offset: Int? = nil) {
        self.chapter = chapter
        self.excerpt = excerpt
        self.utf16Offset = utf16Offset
    }

    static func locate(in text: String, for term: String) -> (excerpt: String, utf16Offset: Int)? {
        guard !term.isEmpty, let match = text.range(of: term, options: [.caseInsensitive, .diacriticInsensitive]) else { return nil }
        let start = text.index(match.lowerBound, offsetBy: -18, limitedBy: text.startIndex) ?? text.startIndex
        let end = text.index(match.upperBound, offsetBy: 32, limitedBy: text.endIndex) ?? text.endIndex
        let snippet = String(text[start..<end]).replacingOccurrences(of: "\n", with: " ")
        let utf16Index = match.lowerBound.samePosition(in: text.utf16) ?? text.utf16.startIndex
        let offset = text.utf16.distance(from: text.utf16.startIndex, to: utf16Index)
        return (snippet, offset)
    }

    static func make(
        chapter: ChapterItem,
        in text: String,
        for term: String,
        mapOffset: ((Int) -> Int)? = nil
    ) -> Self? {
        guard let hit = locate(in: text, for: term) else { return nil }
        let offset = mapOffset?(hit.utf16Offset) ?? hit.utf16Offset
        return Self(chapter: chapter, excerpt: hit.excerpt, utf16Offset: offset)
    }
}

struct ReaderBookSearchSheet: View {
    let requests: () async throws -> [BookExportChapterRequest]
    let searchChapter: (BookExportChapterRequest, String) async throws -> ReaderBookSearchMatch?
    let onSelect: (ReaderBookSearchMatch) -> Void
    let initialQuery: String

    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var matches: [ReaderBookSearchMatch] = []
    @State private var task: Task<Void, Never>?
    @State private var searched = false
    @State private var wasCancelled = false
    @State private var completed = 0
    @State private var total = 0
    @State private var failed = 0
    @State private var errorMessage: String?

    init(
        requests: @escaping () async throws -> [BookExportChapterRequest],
        searchChapter: @escaping (BookExportChapterRequest, String) async throws -> ReaderBookSearchMatch?,
        onSelect: @escaping (ReaderBookSearchMatch) -> Void,
        initialQuery: String = ""
    ) {
        self.requests = requests
        self.searchChapter = searchChapter
        self.onSelect = onSelect
        let trimmed = initialQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        self.initialQuery = trimmed
        _text = State(initialValue: trimmed)
    }

    var body: some View {
        CompatibleNavigationRoot {
            List {
                Section {
                    HStack {
                        TextField("输入正文关键词", text: $text)
                            .submitLabel(.search)
                            .onSubmit(start)
                            .accessibilityIdentifier("reader.search.text")
                        Button("搜索", action: start)
                            .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if searched {
                        HStack {
                            Text("\(completed) / \(total) 章 · \(matches.count) 章命中")
                            Spacer()
                            if task != nil { Button("停止", action: stop) }
                        }
                        if wasCancelled { Text("搜索已停止") }
                        if failed > 0 { Text("有 \(failed) 章读取失败，可再次搜索") }
                        if let errorMessage { Text(errorMessage) }
                        if task == nil && !wasCancelled && errorMessage == nil && matches.isEmpty && failed == 0 {
                            Text("没有找到匹配的章节")
                        }
                    }
                }
                ForEach(matches) { match in
                    Button {
                        stop()
                        onSelect(match)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(match.chapter.title).font(.headline).foregroundStyle(Color.primary)
                            Text(match.excerpt).font(.subheadline).foregroundStyle(Color.secondary).lineLimit(2)
                        }
                    }
                    .accessibilityIdentifier("reader.search.result")
                }
            }
            .navigationTitle("全文搜索")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { stop(); dismiss() } }
            }
        }
        .onAppear {
            if !initialQuery.isEmpty && !searched {
                start()
            }
        }
        .onDisappear { stop() }
    }

    private func stop() {
        if let task { task.cancel(); wasCancelled = true }
        task = nil
    }

    private func start() {
        let term = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        stop()
        matches = []
        completed = 0
        failed = 0
        total = 0
        errorMessage = nil
        searched = true
        wasCancelled = false
        task = Task { @MainActor in
            do {
                let chapters = try await requests()
                try Task.checkCancellation()
                total = chapters.count
                for request in chapters {
                    try Task.checkCancellation()
                    do {
                        let match = try await searchChapter(request, term)
                        try Task.checkCancellation()
                        if let match {
                            matches.append(match)
                        }
                    } catch {
                        try Task.checkCancellation()
                        failed += 1
                    }
                    completed += 1
                }
            } catch {
                guard !Task.isCancelled else { return }
                errorMessage = error.localizedDescription
            }
            if !Task.isCancelled { task = nil }
        }
    }
}
