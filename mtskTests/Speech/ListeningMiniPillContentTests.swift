import Foundation
import Testing
@testable import mtsk

@Suite("Listening mini pill chapter label")
struct ListeningMiniPillContentTests {

    private func makeContent(chapterTitle: String, chapterOrdinal: Int) -> ListeningMiniPillContent {
        ListeningMiniPillContent(
            bookTitle: "我的治愈系游戏",
            chapterOrdinal: chapterOrdinal,
            chapterTitle: chapterTitle,
            sourceID: "",
            coverURL: "",
            coverImage: nil,
            coverSourceType: nil,
            isPlaying: true,
            isLoading: false,
            chapterProgress: 0,
            onTogglePlayback: {},
            onOpenPlayer: {},
            onClose: {}
        )
    }

    @Test func prefersRealChapterTitleOverOrdinal() {
        // 目录前面有版权页等条目时，序号（354）比真实章号（349）大。
        let content = makeContent(chapterTitle: "第349章 我找到你的家人了", chapterOrdinal: 354)
        #expect(content.displayChapterLabel == "第349章 我找到你的家人了")
    }

    @Test func showsNonNumericChapterTitleAsIs() {
        let content = makeContent(chapterTitle: "序章", chapterOrdinal: 1)
        #expect(content.displayChapterLabel == "序章")
    }

    @Test func fallsBackToLocalizedOrdinalWhenTitleMissing() {
        let zh = Locale(identifier: "zh-Hans")
        let en = Locale(identifier: "en")
        #expect(makeContent(chapterTitle: "", chapterOrdinal: 12).displayChapterLabel(locale: zh) == "第 12 章")
        #expect(makeContent(chapterTitle: "  \n ", chapterOrdinal: 12).displayChapterLabel(locale: zh) == "第 12 章")
        #expect(makeContent(chapterTitle: "", chapterOrdinal: 12).displayChapterLabel(locale: en) == "Chapter 12")
        #expect(makeContent(chapterTitle: "  \n ", chapterOrdinal: 12).displayChapterLabel(locale: en) == "Chapter 12")
    }

    @Test func realTitleIgnoresLocale() {
        let content = makeContent(chapterTitle: "第349章 我找到你的家人了", chapterOrdinal: 354)
        #expect(content.displayChapterLabel(locale: Locale(identifier: "en")) == "第349章 我找到你的家人了")
    }

    @Test func trimsChapterTitleWhitespace() {
        let content = makeContent(chapterTitle: "  第3章 开始  ", chapterOrdinal: 5)
        #expect(content.displayChapterLabel == "第3章 开始")
    }
}
