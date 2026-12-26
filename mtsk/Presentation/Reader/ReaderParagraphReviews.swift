import SwiftUI

struct ReaderParagraphSource {
    let sourceID: String
    let context: XBSCommunityContext
}

struct ReaderParagraphSelection: Identifiable {
    let id = UUID()
    let context: XBSCommunityContext
    let chapter: XBSParagraphChapter
    let mark: ReaderParagraphMark
}

/// 列表在用户点击后按需加载，关闭弹窗时 SwiftUI 取消当前任务。
struct ReaderParagraphReviewSheet: View {
    let selection: ReaderParagraphSelection
    @Environment(\.dismiss) private var dismiss
    @State private var attempt = 0
    @State private var reviews: [XBSReview]?
    @State private var failed = false

    var body: some View {
        NavigationView {
            List {
                Text(selection.mark.text)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(4)
                    .accessibilityIdentifier("paragraph.excerpt")
                if failed {
                    Button("加载段评失败，轻点重试") { attempt += 1 }
                } else if let reviews {
                    if reviews.isEmpty {
                        Text("暂无段评").foregroundStyle(.secondary)
                    } else {
                        ForEach(reviews.indices, id: \.self) { index in
                            XBSReviewRow(sourceID: selection.context.normalized.alias, review: reviews[index], isParagraph: true)
                                .accessibilityElement(children: .contain)
                        }
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .listStyle(.plain)
            .navigationTitle("段评")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
        .navigationViewStyle(.stack)
        .task(id: attempt) {
            failed = false
            let context = selection.context
            do {
                let items = try await context.kernel.paragraphReviews(
                    source: context.source, normalized: context.normalized, chapter: selection.chapter,
                    index: selection.mark.index, text: selection.mark.text
                )
                guard !Task.isCancelled else { return }
                reviews = items
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}
