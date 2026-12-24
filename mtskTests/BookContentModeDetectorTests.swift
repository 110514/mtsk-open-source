import Foundation
import Testing
@testable import mtsk

@Suite("Book content mode detector and confirmed cache")
struct BookContentModeDetectorTests {

    // MARK: - 1. Text vs Illustrated Novel vs Comic

    @Test func detectsPlainNovelTextAsText() {
        let novelBody = """
        夜色渐深，山谷里的松涛声一阵紧似一阵。林清远站在石阶尽头，手中握着那卷发黄的旧册子，\
        指尖拂过封面上几乎褪色的墨迹，低声叹道：「这趟远行，终究还是绕不开当年那笔旧账。」\
        远处灯火微明，石桥下溪水潺潺流动，像是在替这座沉睡的小镇记录着不为人知的往事。
        """
        let input = BookContentDetectionInput(
            rawContent: "<p>\(novelBody)</p>",
            cleanContent: novelBody,
            chapterURL: "https://novel.example.com/book/1/chapter/1.html"
        )
        #expect(BookContentModeDetector.detect(from: input) == .text)
    }

    @Test func illustratedNovelWithRichProseAndFewImagesRemainsText() {
        let prose = """
        第一章 雾港重逢。清晨的港口被一层薄雾笼罩，蒸汽船拉响低沉的汽笛，码头上搬运工的吆喝声此起彼伏。\
        苏明月提着藤箱走下舷梯，抬头望见钟楼顶端缓缓转动的指针，忽然想起十年前离开时也是这样一个带着海盐气息的早晨。\
        街角书报亭的老掌柜认出了她，笑着递来一份还带着油墨香气的早报，说道：「小姐回来得正好，城西的旧宅昨日刚修葺完毕。」\
        两人沿着石板路并肩而行，沿途梧桐叶随风飘落，远处的白塔在朝阳下显出温润的轮廓。
        """
        let html = """
        <p>\(prose)</p>
        <img src="https://img.example.com/novel/illust_01.jpg">
        <p>傍晚时分，雨势渐小，檐角的水滴敲打在青石板上，发出清脆而规律的声响。</p>
        <img src="https://img.example.com/novel/illust_02.jpg">
        <img src="https://img.example.com/novel/illust_03.jpg">
        """
        let input = BookContentDetectionInput(
            rawContent: html,
            cleanContent: prose + "\n傍晚时分，雨势渐小，檐角的水滴敲打在青石板上，发出清脆而规律的声响。",
            chapterURL: "https://novel.example.com/book/99/ch1.html"
        )
        #expect(BookContentModeDetector.detect(from: input) == .text)
    }

    @Test func comicWithConsecutiveImagesAndMinimalProseDetectsComic() {
        let html = """
        <div class="comic-pages">
            <img src="https://cdn.example.com/comic/ch1/001.webp">
            <img src="https://cdn.example.com/comic/ch1/002.webp">
            <img src="https://cdn.example.com/comic/ch1/003.webp">
            <img src="https://cdn.example.com/comic/ch1/004.webp">
        </div>
        """
        let input = BookContentDetectionInput(
            rawContent: html,
            cleanContent: "",
            chapterURL: "https://comic.example.com/series/1/ep1"
        )
        #expect(BookContentModeDetector.detect(from: input) == .comic)
    }

    @Test func comicWithExplicitJSONGalleryStructureDetectsComic() {
        let json = #"{"urls":["https://cdn.example.com/p1.jpg","https://cdn.example.com/p2.jpg","https://cdn.example.com/p3.jpg"],"httpHeaders":{"Referer":"https://comic.example.com"}}"#
        let input = BookContentDetectionInput(
            rawContent: json,
            cleanContent: json,
            chapterURL: "https://comic.example.com/ch1"
        )
        #expect(BookContentModeDetector.detect(from: input) == .comic)
    }

    @Test func comicWithPlainImageURLListDetectsComic() {
        let raw = """
        https://cdn.example.com/manga/1/01.png
        https://cdn.example.com/manga/1/02.png
        https://cdn.example.com/manga/1/03.png
        """
        let input = BookContentDetectionInput(
            rawContent: raw,
            cleanContent: raw,
            chapterURL: "https://comic.example.com/manga/1"
        )
        #expect(BookContentModeDetector.detect(from: input) == .comic)
    }

    @Test func singleLonelyImageWithoutProseDoesNotMisdetectAsComic() {
        let html = #"<img src="https://cdn.example.com/banner.jpg">"#
        let input = BookContentDetectionInput(
            rawContent: html,
            cleanContent: "",
            chapterURL: "https://example.com/page/1"
        )
        #expect(BookContentModeDetector.detect(from: input) == nil)
    }

    // MARK: - 2. Video vs Ordinary Webpage Link

    @Test(arguments: [
        "https://cdn.example.com/hls/ep01/index.m3u8?token=abc",
        "https://cdn.example.com/videos/ep01.mp4",
        "https://cdn.example.com/live/room.flv",
        "https://cdn.example.com/dash/manifest.mpd"
    ])
    func explicitVideoStreamURLDetectsVideo(streamURL: String) {
        let input = BookContentDetectionInput(
            rawContent: streamURL,
            cleanContent: streamURL,
            chapterURL: "https://video.example.com/watch/1"
        )
        #expect(BookContentModeDetector.detect(from: input) == .video)
    }

    @Test func videoJSONPayloadAndVideoTagDetectVideo() {
        let jsonPayload = #"{"url":"https://cdn.example.com/ep02.m3u8","httpHeaders":{"Referer":"https://video.example.com"}}"#
        #expect(BookContentModeDetector.detect(from: BookContentDetectionInput(rawContent: jsonPayload)) == .video)

        let htmlTag = #"<video controls><source src="https://cdn.example.com/play/stream" type="video/mp4"></video>"#
        #expect(BookContentModeDetector.detect(from: BookContentDetectionInput(rawContent: htmlTag)) == .video)

        let mimeOnly = BookContentDetectionInput(
            rawContent: "",
            cleanContent: "",
            chapterURL: "https://cdn.example.com/stream?id=42",
            responseMIMEType: "video/mp4"
        )
        #expect(BookContentModeDetector.detect(from: mimeOnly) == .video)
    }

    @Test(arguments: [
        "https://example.com/play/12345.html",
        "https://example.com/episode/ep01.htm",
        "https://example.com/book/88/chapter/1.php",
        "<a href=\"https://example.com/watch/100.html\">第1集</a>"
    ])
    func ordinaryWebpageLinkNeverMisdetectsAsVideo(payload: String) {
        let detected = BookContentModeDetector.detect(
            from: BookContentDetectionInput(
                rawContent: payload,
                cleanContent: payload,
                chapterURL: "https://example.com/book/88"
            )
        )
        #expect(detected != .video)
        #expect(detected == nil)
    }

    // MARK: - 3. Audio Stream Never Misdetected as Video

    @Test(arguments: [
        "https://cdn.example.com/audio/ch01.mp3",
        "https://cdn.example.com/audio/ch01.m4a?sign=123",
        "https://cdn.example.com/audio/ch01.aac",
        "https://cdn.example.com/audio/ch01.ogg",
        "https://cdn.example.com/audio/ch01.wav",
        "https://cdn.example.com/audio/ch01.flac"
    ])
    func explicitAudioStreamURLDetectsAudioNeverVideo(audioURL: String) {
        let input = BookContentDetectionInput(
            rawContent: audioURL,
            cleanContent: audioURL,
            chapterURL: "https://ting.example.com/book/1/ep1"
        )
        let detected = BookContentModeDetector.detect(from: input)
        #expect(detected == .audio)
        #expect(detected != .video)
    }

    @Test func audioMIMEAndAudioTagDetectAudio() {
        let mimeInput = BookContentDetectionInput(
            rawContent: "https://cdn.example.com/stream?id=99",
            cleanContent: "https://cdn.example.com/stream?id=99",
            responseMIMEType: "audio/mpeg; charset=binary"
        )
        #expect(BookContentModeDetector.detect(from: mimeInput) == .audio)

        let audioTag = #"<audio controls src="https://cdn.example.com/episode/1.m4a"></audio>"#
        #expect(BookContentModeDetector.detect(from: BookContentDetectionInput(rawContent: audioTag)) == .audio)

        let jsonAudio = #"{"url":"https://cdn.example.com/track01.flac","httpHeaders":{"Referer":"https://ting.example.com"}}"#
        #expect(BookContentModeDetector.detect(from: BookContentDetectionInput(rawContent: jsonAudio)) == .audio)
    }

    @Test func audioOnlyHLSPlaylistWithHLSMIMEIsAudioNotVideo() {
        let audioPlaylist = """
        #EXTM3U
        #EXT-X-VERSION:3
        #EXTINF:10,
        https://cdn.example.com/audio/001.aac
        #EXTINF:10,
        https://cdn.example.com/audio/002.aac
        """
        let hlsMIME = "application/vnd.apple.mpegurl"
        #expect(BookContentModeDetector.detect(from: BookContentDetectionInput(
            rawContent: audioPlaylist,
            cleanContent: audioPlaylist,
            chapterURL: "https://audio.example.com/book/1/ep1.m3u8",
            responseMIMEType: hlsMIME
        )) == .audio)

        let videoPlaylist = "#EXTM3U\n#EXT-X-VERSION:3\n#EXTINF:10,\nhttps://cdn.example.com/video/001.ts\n"
        #expect(BookContentModeDetector.detect(from: BookContentDetectionInput(
            rawContent: videoPlaylist,
            cleanContent: videoPlaylist,
            responseMIMEType: hlsMIME
        )) == .video)

        // HLS MIME 但拿不到 m3u8 正文时仍按原行为确认视频流。
        #expect(BookContentModeDetector.detect(from: BookContentDetectionInput(
            rawContent: "",
            cleanContent: "",
            responseMIMEType: hlsMIME
        )) == .video)
    }

    // MARK: - 4. Login / Captcha / WAF / Cloudflare Challenge Pages Return nil

    @Test func cloudflareAndWAFChallengePagesReturnNil() {
        let cloudflareHTML = """
        <!DOCTYPE html>
        <html>
        <head><title>Just a moment...</title></head>
        <body>
            <div id="cf-browser-verification">Checking your browser before accessing example.com.</div>
            <script src="/cdn-cgi/challenge-platform/scripts/jsd/main.js"></script>
        </body>
        </html>
        """
        #expect(BookContentModeDetector.detect(from: BookContentDetectionInput(
            rawContent: cloudflareHTML,
            cleanContent: "Just a moment... Checking your browser before accessing example.com."
        )) == nil)

        let wafText = "安全验证：当前访问频率过高，请完成滑动验证后继续访问。"
        #expect(BookContentModeDetector.detect(from: BookContentDetectionInput(
            rawContent: "<p>\(wafText)</p>",
            cleanContent: wafText
        )) == nil)
    }

    @Test func loginWallAndCaptchaPagesReturnNilEvenWithImages() {
        let loginHTML = """
        <html><body>
            <h2>请先登录后阅读完整章节</h2>
            <form action="/login">
                <input type="text" name="username">
                <input type="password" name="password">
                <img src="https://example.com/captcha.png">
                <img src="https://example.com/qr_login.png">
                <img src="https://example.com/logo.png">
            </form>
        </body></html>
        """
        #expect(BookContentModeDetector.detect(from: BookContentDetectionInput(
            rawContent: loginHTML,
            cleanContent: "请先登录后阅读完整章节",
            chapterURL: "https://example.com/book/1/ch1",
            finalURL: "https://example.com/login?next=/book/1/ch1"
        )) == nil)

        let http403 = BookContentDetectionInput(
            rawContent: "https://cdn.example.com/ep1.mp4",
            cleanContent: "https://cdn.example.com/ep1.mp4",
            responseStatusCode: 403
        )
        #expect(BookContentModeDetector.detect(from: http403) == nil)
    }

    // MARK: - 5. Priority Resolution & Confirmed Store Persistence

    @Test func multiLevelPriorityResolutionFollowsExactHierarchy() {
        // 1. 用户手动指定 > 一切
        let manualWins = BookContentModeDetector.resolveMode(
            manualOverride: .comic,
            confirmedKind: .text,
            runtimeDeclaredType: "audio",
            sourceDefaultType: "video"
        )
        #expect(manualWins == BookContentModeResolution(kind: .comic, source: .manualOverride))

        // 2. 已确认的实际正文类型 > 书源脚本动态声明 > 书源默认类型
        let confirmedWins = BookContentModeDetector.resolveMode(
            manualOverride: nil,
            confirmedKind: .audio,
            runtimeDeclaredType: "video",
            sourceDefaultType: "text"
        )
        #expect(confirmedWins == BookContentModeResolution(kind: .audio, source: .confirmedContent))

        // 3. 书源脚本动态声明 > 书源默认类型
        let runtimeWins = BookContentModeDetector.resolveMode(
            manualOverride: nil,
            confirmedKind: nil,
            runtimeDeclaredType: "comic",
            sourceDefaultType: "text"
        )
        #expect(runtimeWins == BookContentModeResolution(kind: .comic, source: .runtimeScript))

        // 4. 书源默认类型 > 文本兜底
        let defaultWins = BookContentModeDetector.resolveMode(
            manualOverride: nil,
            confirmedKind: nil,
            runtimeDeclaredType: nil,
            sourceDefaultType: "video"
        )
        #expect(defaultWins == BookContentModeResolution(kind: .video, source: .sourceDefault))

        // 5. 文本模式兜底
        let fallback = BookContentModeDetector.resolveMode(
            manualOverride: nil,
            confirmedKind: nil,
            runtimeDeclaredType: nil,
            sourceDefaultType: nil
        )
        #expect(fallback == BookContentModeResolution(kind: .text, source: .fallbackText))
    }

    @MainActor
    @Test func confirmedStorePersistsBySourceAndBookIDAndIgnoresNilDetections() throws {
        let suite = "confirmed-book-kind-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let store = ConfirmedBookContentKindStore(defaults: defaults, limit: 3)
        let sourceID = "src-demo"
        let detailURL = "https://demo.example.com/book/42"
        let bookID = "\(sourceID)::\(detailURL)"

        // 登录页识别为 nil，不应写入缓存
        let challengeResult = BookContentModeDetector.detect(from: BookContentDetectionInput(
            rawContent: "<div>请输入验证码后继续访问</div>",
            cleanContent: "请输入验证码后继续访问"
        ))
        #expect(challengeResult == nil)
        #expect(!store.recordIfConfirmed(challengeResult, sourceID: sourceID, bookID: bookID))
        #expect(store.kind(sourceID: sourceID, bookID: bookID) == nil)

        // 确认漫画后持久化，支持 bookID 与裸 detailURL 两种形态命中同一缓存键
        store.record(.comic, sourceID: sourceID, bookID: bookID)
        #expect(store.kind(sourceID: sourceID, bookID: bookID) == .comic)
        #expect(store.kind(sourceID: sourceID, bookID: detailURL) == .comic)

        // 与 BookRuntimeKindStore 协同：已确认类型优先于书源脚本动态声明
        let runtimeStore = BookRuntimeKindStore(defaults: defaults, confirmedStore: store)
        runtimeStore.record(sourceType: "video", sourceID: sourceID, urls: [detailURL])
        #expect(runtimeStore.scriptDeclaredSourceType(sourceID: sourceID, urls: [detailURL]) == "video")
        #expect(runtimeStore.sourceType(sourceID: sourceID, urls: [detailURL]) == "comic")

        let resolution = runtimeStore.resolvedContentMode(
            sourceID: sourceID,
            bookID: bookID,
            urls: [detailURL],
            manualOverride: nil,
            sourceDefaultType: "text"
        )
        #expect(resolution == BookContentModeResolution(kind: .comic, source: .confirmedContent))

        // 手动覆盖优先级高于已确认类型
        let manualResolution = runtimeStore.resolvedContentMode(
            sourceID: sourceID,
            bookID: bookID,
            urls: [detailURL],
            manualOverride: .text,
            sourceDefaultType: "video"
        )
        #expect(manualResolution == BookContentModeResolution(kind: .text, source: .manualOverride))
    }
}
