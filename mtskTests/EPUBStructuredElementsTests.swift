import Foundation
import XCTest
@testable import mtsk

final class EPUBStructuredElementsTests: XCTestCase {
    private func makeMinimalPNGData() -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24))
        return renderer.pngData { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
    }

    func testExtractsFootnotesTablesAndChapterImagesWhileKeepingSpeechOffsetsAligned() async throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("epub-struct-test-\(UUID().uuidString)", isDirectory: true)
        let contentsDir = dir.appendingPathComponent("contents", isDirectory: true)
        let imagesDir = contentsDir.appendingPathComponent("images", isDirectory: true)
        try FileManager.default.createDirectory(at: imagesDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let png = makeMinimalPNGData()
        try png.write(to: imagesDir.appendingPathComponent("fig1.png"))
        try png.write(to: imagesDir.appendingPathComponent("fig2.png"))

        let xhtml = """
        <?xml version="1.0" encoding="utf-8"?>
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
        <head><title>测试章</title></head>
        <body>
          <p>正文引用了一个注释<a epub:type="noteref" href="#fn1">[1]</a>。</p>
          <table>
            <caption>版本对比</caption>
            <thead><tr><th rowspan="2">引擎</th><th colspan="2">特性</th></tr>
            <tr><th>名称</th><th>版本</th></tr></thead>
            <tbody>
              <tr><td id="engine">CoreText</td><td>原生态排版</td></tr>
              <tr><td>PDFKit</td><td>切白边与重排</td></tr>
            </tbody>
          </table>
          <p><img src="images/fig1.png" alt="插图一"/></p>
          <p><img src="images/fig2.png" alt="插图二"/></p>
          <aside id="fn1" epub:type="footnote" hidden="hidden">这是第一条详细脚注说明。</aside>
        </body>
        </html>
        """
        try Data(xhtml.utf8).write(to: contentsDir.appendingPathComponent("ch1.xhtml"))

        let book = LocalBook(
            id: "epub-struct-book",
            title: "精排测试",
            author: "Tester",
            format: .epub,
            chapters: [.init(path: "ch1.xhtml", title: "测试章")],
            navigation: [.init(path: "ch1.xhtml", title: "测试章")],
            coverPath: nil,
            importedAt: Date()
        )
        let reader = LocalBookPublicationReader(book: book, directoryURL: dir)
        let uncachedSpeech = try await reader.speechText(at: 0)
        let chapter = try await reader.chapter(at: 0)

        // 1. Footnote extracted and linked with local-footnote action
        XCTAssertEqual(chapter.footnotes.count, 1)
        let note = try XCTUnwrap(chapter.footnotes.values.first)
        XCTAssertEqual(note.title, "[1]")
        XCTAssertEqual(note.body, "这是第一条详细脚注说明。")
        XCTAssertFalse(note.canNavigate)
        XCTAssertFalse(uncachedSpeech.contains("这是第一条详细脚注说明。"))
        XCTAssertTrue(chapter.mediaHTML.contains("local-footnote:\(note.id)"))

        // 2. Table extracted with caption, headers, and rows
        XCTAssertEqual(chapter.tables.count, 1)
        let table = try XCTUnwrap(chapter.tables.values.first)
        XCTAssertEqual(table.caption, "版本对比")
        XCTAssertEqual(table.headers, ["引擎", "特性 / 名称", "特性 / 版本"])
        XCTAssertEqual(table.rows.count, 2)
        XCTAssertEqual(table.rows[0], ["CoreText", "原生态排版"])
        XCTAssertTrue(chapter.mediaHTML.contains("local-table:\(table.id)"))
        XCTAssertEqual(chapter.anchors["engine"], (chapter.text as NSString).range(of: "CoreText").location)
        XCTAssertTrue(uncachedSpeech.contains("CoreText"))
        XCTAssertTrue(uncachedSpeech.contains("原生态排版"))

        // 3. Chapter images collected for gallery preview
        XCTAssertEqual(chapter.chapterImages.map(\.path), ["images/fig1.png", "images/fig2.png"])
        XCTAssertEqual(chapter.chapterImages.map(\.alt), ["插图一", "插图二"])

        // 4. Speech text stays aligned with display text (same UTF-16 length)
        let speechText = try await reader.speechText(at: 0)
        XCTAssertEqual(speechText.utf16.count, chapter.text.utf16.count)
        XCTAssertEqual(uncachedSpeech, speechText)
    }

    func testNativeEPUBOffersOriginalControlsForLocalAudioAndVideo() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = dir.appendingPathComponent("contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        for file in ["voice.mp3", "clip.mp4"] {
            try Data([1]).write(to: contents.appendingPathComponent(file))
        }
        let html = """
        <p>片头</p>
        <audio src='voice.mp3'></audio>
        <video><source src='clip.mp4'/></video>
        <audio src='missing.mp3'>音频说明</audio>
        <video src='https://example.invalid/movie.mp4'>视频说明</video>
        <p id='end'>片尾</p>
        """
        try Data(html.utf8).write(to: contents.appendingPathComponent("media.xhtml"))
        let book = LocalBook(id: "media", title: "Media", author: "", format: .epub,
                             chapters: [.init(path: "media.xhtml", title: "Media")], navigation: [], coverPath: nil, importedAt: Date())

        let reader = LocalBookPublicationReader(book: book, directoryURL: dir)
        let speech = try await reader.speechText(at: 0)
        let chapter = try await reader.chapter(at: 0)
        let media = ReaderInlineMedia.attachments(in: chapter.mediaHTML)
        XCTAssertEqual(media.map(\.action), ["local-epub-media:media-1", "local-epub-media:media-2"])
        XCTAssertEqual(chapter.mediaItems.count, 2)
        XCTAssertEqual(chapter.mediaItems["media-1"], .init(id: "media-1", kind: .audio, relativePath: "voice.mp3", title: "voice"))
        XCTAssertEqual(chapter.mediaItems["media-2"], .init(id: "media-2", kind: .video, relativePath: "clip.mp4", title: "clip"))
        XCTAssertEqual(chapter.anchors["end"], (chapter.text as NSString).range(of: "片尾").location)
        XCTAssertTrue(chapter.text.contains("音频说明"))
        XCTAssertTrue(chapter.text.contains("视频说明"))
        XCTAssertEqual(chapter.speechText, speech)
        XCTAssertEqual(chapter.text.utf16.count, speech.utf16.count)
    }

    func testLocalVideoPrefersNativeSourceAndRejectsTraversal() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = dir.appendingPathComponent("contents", isDirectory: true)
        let mediaDir = contents.appendingPathComponent("media", isDirectory: true)
        try FileManager.default.createDirectory(at: mediaDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data([1]).write(to: contents.appendingPathComponent("clip.webm"))
        try Data([2]).write(to: mediaDir.appendingPathComponent("100% pure.mp4"))
        try Data([3]).write(to: dir.appendingPathComponent("outside.mp4"))

        let html = """
        <video title="章节演示" src="  "><source src="clip.webm"/><source src="media\\100% pure.mp4"/></video>
        <video src="../outside.mp4">越界回退</video>
        <img src="missing.png" alt="缺失插图"/>
        <a href="#">回到顶部</a>
        """
        try Data(html.utf8).write(to: contents.appendingPathComponent("video.xhtml"))
        let book = LocalBook(id: "video-test", title: "Video", author: "", format: .epub,
                             chapters: [.init(path: "video.xhtml", title: "Video")], navigation: [], coverPath: nil, importedAt: Date())

        let reader = LocalBookPublicationReader(book: book, directoryURL: dir)
        let uncachedSpeech = try await reader.speechText(at: 0)
        let chapter = try await reader.chapter(at: 0)
        XCTAssertEqual(chapter.mediaItems.count, 1)
        let item = try XCTUnwrap(chapter.mediaItems["media-1"])
        XCTAssertEqual(item, .init(id: "media-1", kind: .video, relativePath: "media/100%25%20pure.mp4", title: "章节演示"))
        let resolvedURL = try LocalBookFiles.resource(item.relativePath, in: contents)
        XCTAssertEqual(resolvedURL.standardizedFileURL.path, mediaDir.appendingPathComponent("100% pure.mp4").standardizedFileURL.path)
        let trailingHash = try XCTUnwrap(LocalBookFiles.resolveHref("video.xhtml#", relativeTo: contents, in: contents))
        XCTAssertEqual(trailingHash.storedPath, "video.xhtml")
        XCTAssertNil(trailingHash.fragment)
        XCTAssertEqual(ReaderInlineMedia.attachments(in: chapter.mediaHTML).map(\.action), ["local-epub-media:media-1"])
        XCTAssertTrue(chapter.text.contains("越界回退"))
        XCTAssertTrue(chapter.text.contains("[缺失插图]"))
        XCTAssertEqual(chapter.speechText, uncachedSpeech)
        XCTAssertEqual(chapter.text.utf16.count, uncachedSpeech.utf16.count)
    }

    func testInlineVideoPosterAndMediaSizingKeepReflowLayoutBalanced() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = dir.appendingPathComponent("contents", isDirectory: true)
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let posterData = makeMinimalPNGData()
        try posterData.write(to: contents.appendingPathComponent("poster.png"))
        try Data([1]).write(to: contents.appendingPathComponent("clip.mp4"))
        try Data([2]).write(to: contents.appendingPathComponent("voice.mp3"))

        let html = """
        <video title="带封面视频" poster="poster.png" src="clip.mp4"></video>
        <audio title="旁白音频" src="voice.mp3"></audio>
        """
        try Data(html.utf8).write(to: contents.appendingPathComponent("inline.xhtml"))
        let book = LocalBook(id: "inline-media", title: "Inline", author: "", format: .epub,
                             chapters: [.init(path: "inline.xhtml", title: "Inline")], navigation: [], coverPath: nil, importedAt: Date())

        let reader = LocalBookPublicationReader(book: book, directoryURL: dir)
        let speech = try await reader.speechText(at: 0)
        let chapter = try await reader.chapter(at: 0)
        let attachments = ReaderInlineMedia.attachments(in: chapter.mediaHTML)
        XCTAssertEqual(attachments.count, 2)
        XCTAssertNotNil(attachments[0].bitmapData)
        XCTAssertEqual(attachments[0].action, "local-epub-media:media-1")
        XCTAssertNil(attachments[1].bitmapData)
        XCTAssertEqual(attachments[1].action, "local-epub-media:media-2")
        XCTAssertEqual(chapter.speechText, speech)
        XCTAssertEqual(chapter.text.utf16.count, speech.utf16.count)

        let videoSize = attachments[0].size(fontSize: 18, maxWidth: 680, maxHeight: 700)
        XCTAssertEqual(videoSize.width, 680, accuracy: 0.5)
        XCTAssertLessThanOrEqual(videoSize.height, 700 * 0.52 + 0.5)

        let audioSize = attachments[1].size(fontSize: 18, maxWidth: 680, maxHeight: 700)
        XCTAssertEqual(audioSize.width, 680, accuracy: 0.5)
        XCTAssertLessThanOrEqual(audioSize.height, 72.5)

        // Short banner poster (e.g. 640x60) keeps >= 140pt height so controls do not clip;
        // tall portrait video (e.g. 300x900) stays capped <= 52% of viewport height.
        let bannerPNG = UIGraphicsImageRenderer(size: CGSize(width: 640, height: 60)).pngData { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 640, height: 60))
        }
        let portraitPNG = UIGraphicsImageRenderer(size: CGSize(width: 300, height: 900)).pngData { ctx in
            UIColor.systemBlue.setFill()
            ctx.fill(CGRect(x: 0, y: 0, width: 300, height: 900))
        }
        let bannerJPG = try XCTUnwrap(UIImage(data: bannerPNG)?.jpegData(compressionQuality: 0.8))
        let portraitJPG = try XCTUnwrap(UIImage(data: portraitPNG)?.jpegData(compressionQuality: 0.8))
        let bannerOptions = #"{"click":"local-epub-media:media-9","style":"full","alt":"横幅视频"}"#
        let portraitOptions = #"{"click":"local-epub-media:media-10","style":"full","alt":"竖屏视频"}"#
        let bannerAttachment = try XCTUnwrap(ReaderInlineMediaAttachment(source: "data:image/jpeg;base64,\(bannerJPG.base64EncodedString()),\(bannerOptions)"))
        let portraitAttachment = try XCTUnwrap(ReaderInlineMediaAttachment(source: "data:image/jpeg;base64,\(portraitJPG.base64EncodedString()),\(portraitOptions)"))
        XCTAssertGreaterThanOrEqual(bannerAttachment.size(fontSize: 18, maxWidth: 680, maxHeight: 700).height, 140)
        XCTAssertLessThanOrEqual(portraitAttachment.size(fontSize: 18, maxWidth: 680, maxHeight: 700).height, 700 * 0.52 + 0.5)
    }

    func testLocalPublicationStyleIsolationAcrossModes() {
        let fixedCSS = LocalPublicationStyle.makeCSS(
            ink: "rgba(255,255,255,1.0)",
            isDark: true,
            preservesPublisherStyles: true,
            isFixedLayout: true
        )
        XCTAssertTrue(fixedCSS.contains(":where(html){color-scheme:dark;}"))
        XCTAssertTrue(fixedCSS.contains(":where(body){color:rgba(255,255,255,1.0);}"))
        XCTAssertFalse(fixedCSS.contains("!important"))

        let publisherDarkCSS = LocalPublicationStyle.makeCSS(
            ink: "rgba(235,235,235,1.0)",
            isDark: true,
            preservesPublisherStyles: true
        )
        XCTAssertTrue(publisherDarkCSS.contains("background-color:transparent!important;background-image:none!important;"))
        XCTAssertTrue(publisherDarkCSS.contains("body a,body a *{color:#7AB7FF!important;}"))
        XCTAssertTrue(publisherDarkCSS.contains("mark{background:rgba(255,214,10,0.28)!important;color:rgba(235,235,235,1.0)!important;}"))
        XCTAssertTrue(publisherDarkCSS.contains("blockquote{background:"))
        XCTAssertTrue(publisherDarkCSS.contains("pre,code{color:rgba(235,235,235,1.0)!important;"))
        XCTAssertTrue(publisherDarkCSS.contains("pre{overflow-x:auto;}pre code{background:transparent!important;}"))
        XCTAssertTrue(publisherDarkCSS.contains("th{background:"))
        let colorRule = publisherDarkCSS.components(separatedBy: "\n").first { $0.contains("color:inherit!important") } ?? ""
        let backgroundRule = publisherDarkCSS.components(separatedBy: "\n").first { $0.contains("background-color:transparent!important") } ?? ""
        XCTAssertFalse(colorRule.contains("svg"))
        XCTAssertFalse(colorRule.contains("img"))
        XCTAssertFalse(backgroundRule.contains("svg"))
        XCTAssertFalse(backgroundRule.contains("img"))
        XCTAssertTrue(publisherDarkCSS.contains("img,svg,video,canvas{max-width:100%;}img{height:auto;}"))

        let publisherLightCSS = LocalPublicationStyle.makeCSS(
            ink: "rgba(32,32,32,1.0)",
            isDark: false,
            preservesPublisherStyles: true
        )
        XCTAssertTrue(publisherLightCSS.contains(":where(html){color-scheme:light;}"))
        XCTAssertTrue(publisherLightCSS.contains(":where(body){color:rgba(32,32,32,1.0);}"))
        XCTAssertFalse(publisherLightCSS.contains("background-color:transparent!important"))
        XCTAssertFalse(publisherLightCSS.contains("background-image:none!important"))
        XCTAssertFalse(publisherLightCSS.contains("color:inherit!important"))
        XCTAssertTrue(publisherLightCSS.contains("img,svg,video,canvas{max-width:100%;}img{height:auto;}"))

        let typography = LocalPublicationStyle.TypographyParameters(
            fontFace: "",
            family: "-apple-system",
            size: 18,
            cssWeight: 400,
            lineHeight: 28,
            horizontalPadding: 20,
            align: "justify",
            wordSpacing: 0.5,
            paragraphSpacing: 12,
            headIndentCharacters: 2,
            titleAlign: "left",
            titleSize: 22,
            titleLineHeight: 30,
            titleTopSpacing: 16,
            titleBottomSpacing: 10
        )
        let customCSS = LocalPublicationStyle.makeCSS(
            ink: "rgba(235,235,235,1.0)",
            isDark: true,
            preservesPublisherStyles: false,
            typography: typography
        )
        XCTAssertTrue(customCSS.contains("h4,h5,h6{color:rgba(235,235,235,1.0)!important;"))
        XCTAssertTrue(customCSS.contains("blockquote{background:"))
        XCTAssertTrue(customCSS.contains("pre,code{color:rgba(235,235,235,1.0)!important;"))
        XCTAssertTrue(customCSS.contains("td,th{border-color:"))
        XCTAssertTrue(customCSS.contains("body a,body a *{color:#7AB7FF!important;}"))
        XCTAssertTrue(customCSS.contains("p,div,span,li{font-weight:inherit!important;}"))
        let weightRule = customCSS.components(separatedBy: "\n").first { $0.contains("font-weight:inherit!important") } ?? ""
        XCTAssertEqual(weightRule, "p,div,span,li{font-weight:inherit!important;}")
        XCTAssertTrue(customCSS.contains("mark{background:rgba(255,214,10,0.28)!important;color:rgba(235,235,235,1.0)!important;}"))
    }

    func testExplicitNoterefResolvesANoteInAnotherXHTMLFile() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let contents = dir.appendingPathComponent("contents")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try Data("<p>甲<a role='doc-noteref' href='notes.xhtml#fn'>①</a></p>".utf8)
            .write(to: contents.appendingPathComponent("ch.xhtml"))
        try Data("<section hidden><aside id='fn' epub:type='footnote'>独立文件里的注释</aside></section>".utf8)
            .write(to: contents.appendingPathComponent("notes.xhtml"))
        let book = LocalBook(id: "notes", title: "Test", author: "", format: .epub,
                             chapters: [.init(path: "ch.xhtml", title: "一")], navigation: [], coverPath: nil, importedAt: Date())
        let reader = LocalBookPublicationReader(book: book, directoryURL: dir)
        let chapter = try await reader.chapter(at: 0)
        let note = try XCTUnwrap(chapter.footnotes.values.first)
        XCTAssertTrue(ReaderInlineMedia.attachments(in: chapter.mediaHTML).contains { $0.action == "local-footnote:" + note.id })
        let resolved = try await reader.resolveFootnote(note)
        XCTAssertEqual(resolved?.body, "独立文件里的注释")
        XCTAssertEqual(resolved?.canNavigate, false)
        XCTAssertEqual(resolved?.targetPath, "notes.xhtml#fn")
    }

    @MainActor
    func testDelayedActiveTimeControlCallbackDoesNotStealYieldedPlaybackOwnership() {
        let center = NotificationCenter()
        let ownership = PlaybackOwnership(notificationCenter: center)
        let controller = LocalEPUBPlaybackController(playbackOwnership: ownership)
        defer { controller.stop() }

        let dummyURL = URL(fileURLWithPath: "/tmp/mtsk-ownership-race-test.mp4")
        controller.play(url: dummyURL, kind: .video, host: nil)
        XCTAssertEqual(ownership.current, controller.playbackClaim)

        // 1. 模拟播放中排队了一条 active KVO 通知。
        let staleEvent = controller.captureTimeControlEvent()

        // 2. 在该回调执行前，听书/有声书声明新的播放所有权，同步暂停 EPUB 播放。
        let readAloudClaim = PlaybackOwnership.Claim(kind: .readAloud, id: UUID())
        var readAloudWasPaused = false
        let readAloudObserver = ownership.observeOtherClaims(excluding: { readAloudClaim }) {
            readAloudWasPaused = true
        }
        defer { center.removeObserver(readAloudObserver) }
        ownership.claim(readAloudClaim)
        XCTAssertEqual(ownership.current, readAloudClaim)
        XCTAssertEqual(controller.player?.rate, 0)

        // 3. 延迟的旧 active 回调到达：无论按实时暂停态还是极端模拟活跃态，都不得抢回所有权。
        controller.handleTimeControlStatusChange(token: staleEvent.token, observedEpoch: staleEvent.epoch)
        XCTAssertEqual(ownership.current, readAloudClaim)
        XCTAssertFalse(readAloudWasPaused)

        controller.handleTimeControlStatusChange(
            token: staleEvent.token,
            observedEpoch: staleEvent.epoch,
            liveIsActiveOverride: true
        )
        XCTAssertEqual(ownership.current, readAloudClaim)
        XCTAssertFalse(readAloudWasPaused)

        // 4. 全屏 AVKit 中由用户主动继续播放的新回调必须正常重新获取所有权。
        controller.beginFullscreen(url: dummyURL, kind: .video, host: nil)
        ownership.claim(readAloudClaim)
        readAloudWasPaused = false
        XCTAssertEqual(ownership.current, readAloudClaim)

        let staleFullscreenEvent = controller.captureTimeControlEvent()
        let audioBookClaim = PlaybackOwnership.Claim(kind: .audioBook, id: UUID())
        ownership.claim(audioBookClaim)
        controller.handleTimeControlStatusChange(
            token: staleFullscreenEvent.token,
            observedEpoch: staleFullscreenEvent.epoch,
            liveIsActiveOverride: true
        )
        XCTAssertEqual(ownership.current, audioBookClaim)

        let userResumeEvent = controller.captureTimeControlEvent()
        controller.handleTimeControlStatusChange(
            token: userResumeEvent.token,
            observedEpoch: userResumeEvent.epoch,
            liveIsActiveOverride: true
        )
        XCTAssertEqual(ownership.current, controller.playbackClaim)
    }
}
