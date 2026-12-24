//
//  BookContentModeDetector.swift
//  mtsk
//
//  根据实际正文内容自动识别阅读模式（文本 / 漫画 / 视频 / 音频），
//  并提供多级优先级解析（用户手动指定 > 已确认的实际正文类型 > 书源脚本动态声明 > 书源默认类型 > 文本兜底）。
//

import Foundation

/// 正文识别输入（纯值类型，无网络或主线程依赖，便于单元测试与流水线复用）。
struct BookContentDetectionInput: Sendable, Equatable {
    let rawContent: String
    let cleanContent: String
    let chapterURL: String?
    let finalURL: String?
    let responseMIMEType: String?
    let responseStatusCode: Int?

    init(
        rawContent: String,
        cleanContent: String = "",
        chapterURL: String? = nil,
        finalURL: String? = nil,
        responseMIMEType: String? = nil,
        responseStatusCode: Int? = nil
    ) {
        self.rawContent = rawContent
        self.cleanContent = cleanContent
        self.chapterURL = chapterURL
        self.finalURL = finalURL
        self.responseMIMEType = responseMIMEType
        self.responseStatusCode = responseStatusCode
    }
}

/// 多级阅读模式解析命中来源。
enum BookContentModeResolutionSource: String, Sendable, Equatable {
    /// 用户手动指定阅读模式（最高优先级，书源级手动模式覆盖）。
    case manualOverride
    /// 已根据实际正文内容确认并缓存的类型。
    case confirmedContent
    /// 书源脚本（目录/搜索/详情）动态声明的 `book.type`。
    case runtimeScript
    /// 书源默认声明的 `bookSourceType`。
    case sourceDefault
    /// 文本模式兜底。
    case fallbackText
}

/// 多级阅读模式解析结果。
struct BookContentModeResolution: Sendable, Equatable {
    let kind: BookSourceKind
    let source: BookContentModeResolutionSource

    var sourceTypeString: String { kind.stringValue }

    var destinationKind: ReaderDestinationKind {
        ReaderDestinationKind(sourceType: kind.stringValue)
    }
}

/// 纯函数正文类型识别器。
/// 严格防误判原则：
/// 1. 登录墙、验证码、WAF/Cloudflare 挑战页、HTTP 4xx/5xx 一律返回 `nil`（不确认、不写入缓存）。
/// 2. 明确音频流（`.mp3`/`.m4a`/`.aac`/`.ogg`/`.wav`/`.flac`、`audio/*`、`<audio>`）判 `.audio`，绝不误判为 `.video`。
/// 3. 明确视频流（`.m3u8`/`.mp4`/`.flv`/`.mpd`、`video/*`、`<video>` 流媒体特征）判 `.video`，普通 `.html` 网页链接绝不误判。
/// 4. 插图小说（有效文字 + 少量配图）判 `.text`；仅当几乎无正文文本且含多张连续漫画图或明确漫画图集结构时判 `.comic`。
enum BookContentModeDetector {

    // MARK: - Priority Resolution

    /// 多级识别优先级解析：
    /// `用户手动指定 > 已确认的实际正文类型 > 书源脚本动态声明 > 书源默认类型 > 文本模式兜底`。
    static func resolveMode(
        manualOverride: BookSourceKind? = nil,
        confirmedKind: BookSourceKind? = nil,
        runtimeDeclaredType: String? = nil,
        sourceDefaultType: String? = nil
    ) -> BookContentModeResolution {
        if let manual = normalizedReadingKind(manualOverride) {
            return BookContentModeResolution(kind: manual, source: .manualOverride)
        }
        if let confirmed = normalizedReadingKind(confirmedKind) {
            return BookContentModeResolution(kind: confirmed, source: .confirmedContent)
        }
        if let runtime = normalizedReadingKind(fromString: runtimeDeclaredType) {
            return BookContentModeResolution(kind: runtime, source: .runtimeScript)
        }
        if let sourceDefault = normalizedReadingKind(fromString: sourceDefaultType) {
            return BookContentModeResolution(kind: sourceDefault, source: .sourceDefault)
        }
        return BookContentModeResolution(kind: .text, source: .fallbackText)
    }

    static func normalizedReadingKind(_ kind: BookSourceKind?) -> BookSourceKind? {
        guard let kind else { return nil }
        switch kind {
        case .text, .audio, .comic, .video:
            return kind
        case .file:
            return nil
        }
    }

    static func normalizedReadingKind(fromString raw: String?) -> BookSourceKind? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !trimmed.isEmpty else {
            return nil
        }
        switch trimmed {
        case "audio", "1", "tts":
            return .audio
        case "comic", "image", "manga", "picture", "2":
            return .comic
        case "video", "4":
            return .video
        case "text", "0":
            return .text
        default:
            if normalizedSourceType(trimmed) == "video" {
                return .video
            }
            return nil
        }
    }

    // MARK: - Public Detection Entry Points

    static func detect(
        content: ChapterContentModel,
        chapterURL: String?,
        report: SourceRunReport? = nil,
        responseMIMEType: String? = nil
    ) -> BookSourceKind? {
        detect(from: BookContentDetectionInput(
            rawContent: content.rawContent,
            cleanContent: content.cleanContent,
            chapterURL: chapterURL,
            finalURL: content.finalURL ?? report?.finalResponseURL,
            responseMIMEType: responseMIMEType,
            responseStatusCode: report?.responseStatusCode
        ))
    }

    static func detect(from input: BookContentDetectionInput) -> BookSourceKind? {
        // 1. 非 2xx HTTP 响应一律不确认，防止错误页/401/403/429/503 锁死模式。
        if let statusCode = input.responseStatusCode, !(200..<300).contains(statusCode) {
            return nil
        }

        let trimmedRaw = input.rawContent.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedClean = input.cleanContent.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedMIME = normalizedMIMEType(input.responseMIMEType)
        let primaryPayload = trimmedRaw.isEmpty ? trimmedClean : trimmedRaw

        // 直接媒体响应 MIME（即使 body 未解成文本也可确认）。
        // HLS 的 MIME 同时用于纯音频与视频流，留给下面按播放列表内容区分，不能在这里一律判视频。
        if let mime = normalizedMIME {
            if isAudioMIMEType(mime) { return .audio }
            if isVideoMIMEType(mime), !isHLSMIMEType(mime) { return .video }
            if isHLSMIMEType(mime), !primaryPayload.hasPrefix("#EXTM3U") { return .video }
        }

        guard !primaryPayload.isEmpty else { return nil }

        let visibleProse = extractVisibleProse(raw: trimmedRaw, clean: trimmedClean)
        let effectiveTextLength = compactCharacterCount(visibleProse)

        // 2. 登录页 / 验证码 / WAF / Cloudflare 挑战页：一律返回 nil，不确认不入缓存。
        if isAccessGateOrChallengePage(
            raw: trimmedRaw,
            clean: trimmedClean,
            visibleProse: visibleProse,
            effectiveTextLength: effectiveTextLength,
            chapterURL: input.chapterURL,
            finalURL: input.finalURL
        ) {
            return nil
        }

        // 3. HLS 原始播放列表检测（区分纯音频流与视频流；HLS MIME 下播放列表无法区分时仍按视频兜底）
        if let playlistKind = detectHLSPlaylistKind(primaryPayload) {
            return playlistKind
        }
        if let mime = normalizedMIME, isHLSMIMEType(mime) {
            return .video
        }

        // 4. 明确音频流检测（优先于视频检测，杜绝音频流误判为视频）
        if effectiveTextLength < 200,
           isExplicitAudioPayload(
               raw: trimmedRaw,
               clean: trimmedClean,
               baseURL: input.finalURL ?? input.chapterURL ?? ""
           ) {
            return .audio
        }

        // 5. 明确视频流检测（严格要求视频流 URL/扩展名/MIME 或 <video> 流媒体特征，普通 .html 链接绝不误判）
        if effectiveTextLength < 200,
           isExplicitVideoPayload(
               raw: trimmedRaw,
               clean: trimmedClean,
               baseURL: input.finalURL ?? input.chapterURL ?? ""
           ) {
            return .video
        }

        // 6. 漫画 vs 插图小说 vs 文本检测
        let comicSignal = inspectComicSignal(
            raw: trimmedRaw,
            clean: trimmedClean,
            baseURL: input.finalURL ?? input.chapterURL ?? "",
            effectiveTextLength: effectiveTextLength
        )
        if comicSignal.isComic {
            return .comic
        }

        // 7. 可读文本确认（插图小说含较多有效文字 + 配图也在此稳稳判为 .text）
        if isConfirmedReadableText(
            visibleProse: visibleProse,
            effectiveTextLength: effectiveTextLength,
            chapterURL: input.chapterURL
        ) {
            return .text
        }

        return nil
    }

    // MARK: - Anti-Misdetection: Login / Captcha / WAF / Challenge

    private static let strongChallengeSignatures: [String] = [
        "cf-browser-verification",
        "cdn-cgi/challenge-platform",
        "challenges.cloudflare.com",
        "cf_chl_opt",
        "cf_chl_managed",
        "__cf_chl_",
        "cf-turnstile",
        "attention required! | cloudflare",
        "ddos protection by cloudflare",
        "checking your browser before accessing",
        "g-recaptcha",
        "h-captcha",
        "hcaptcha.com",
        "geetest",
        "tencentcaptcha",
        "waf_js_challenge",
        "aliyun_waf",
        "yundun_waf",
        "baiduyunjiasu"
    ]

    private static let mediumChallengeKeywords: [String] = [
        "just a moment",
        "verify you are human",
        "please verify you are a human",
        "human verification",
        "security check",
        "access denied",
        "403 forbidden",
        "too many requests",
        "人机验证",
        "安全验证",
        "滑动验证",
        "点击验证",
        "安全检测中",
        "正在进行安全检查",
        "访问频率过高",
        "请求过于频繁",
        "图形验证码",
        "请输入验证码",
        "输入验证码",
        "请完成验证"
    ]

    private static let loginGateKeywords: [String] = [
        "请先登录",
        "请登录后",
        "登录后查看",
        "登录后阅读",
        "需要登录",
        "请登录账号",
        "账号登录",
        "手机登录",
        "扫码登录",
        "登录/注册",
        "立即登录",
        "会员登录",
        "please log in",
        "please sign in",
        "sign in to continue",
        "login required",
        "log in to continue",
        "captcha required",
        "访问受限"
    ]

    private static let gateURLPathMarkers: [String] = [
        "/login",
        "/signin",
        "/sign-in",
        "/passport",
        "/auth/login",
        "/captcha",
        "/verify",
        "/challenge",
        "/cdn-cgi/challenge"
    ]

    private static let passwordInputRegex = try! NSRegularExpression(
        pattern: #"(?is)<input\b[^>]*\btype\s*=\s*["']?password["']?"#
    )

    private static func isAccessGateOrChallengePage(
        raw: String,
        clean: String,
        visibleProse: String,
        effectiveTextLength: Int,
        chapterURL: String?,
        finalURL: String?
    ) -> Bool {
        let combinedLower = (raw + "\n" + clean).lowercased()

        // 强技术特征（Cloudflare / Turnstile / reCAPTCHA / WAF 挑战脚本）：
        // 即使页面混有 HTML/脚本文案，只要正文极短或明显不是长篇小说，直接判为挑战页。
        if effectiveTextLength < 500,
           strongChallengeSignatures.contains(where: { combinedLower.contains($0) }) {
            return true
        }

        // 含密码输入框且正文较短：典型登录页。
        if effectiveTextLength < 500,
           passwordInputRegex.firstMatch(in: raw, range: NSRange(raw.startIndex..., in: raw)) != nil {
            return true
        }

        // 重定向或落点 URL 本身明确指向登录/验证/挑战路径，且缺乏长篇正文。
        if effectiveTextLength < 400 {
            let candidateURLs = [finalURL, chapterURL].compactMap { $0?.lowercased() }
            if candidateURLs.contains(where: { url in gateURLPathMarkers.contains(where: { url.contains($0) }) }) {
                return true
            }
        }

        // 中等强度验证/登录文案：仅在正文较短时触发，避免误杀长篇小说情节里出现“登录/验证码”字样。
        if effectiveTextLength < 300 {
            let proseLower = visibleProse.lowercased()
            if mediumChallengeKeywords.contains(where: { proseLower.contains($0) || combinedLower.contains($0) }) {
                return true
            }
            if loginGateKeywords.contains(where: { proseLower.contains($0) }) {
                return true
            }
        }

        return false
    }

    // MARK: - Media Stream Detection (Audio & Video)

    private static let audioExtensions: Set<String> = [
        "mp3", "m4a", "aac", "ogg", "oga", "opus", "wav", "flac", "wma", "amr", "caf", "aiff", "aif"
    ]

    private static let videoExtensions: Set<String> = [
        "m3u8", "mp4", "m4v", "flv", "mpd", "webm", "mkv", "mov", "ts", "f4v", "avi"
    ]

    private static let webpageExtensions: Set<String> = [
        "html", "htm", "shtml", "xhtml", "php", "asp", "aspx", "jsp", "do", "cgi"
    ]

    private static let imageExtensions: Set<String> = [
        "jpg", "jpeg", "png", "webp", "gif", "bmp", "avif", "heic", "heif", "svg"
    ]

    private static let audioTagRegex = try! NSRegularExpression(
        pattern: #"(?is)<audio\b[^>]*>(.*?)</audio>|<audio\b[^>]*>"#
    )

    private static let videoTagRegex = try! NSRegularExpression(
        pattern: #"(?is)<video\b[^>]*>(.*?)</video>|<video\b[^>]*>"#
    )

    private static let mediaSrcAttributeRegex = try! NSRegularExpression(
        pattern: #"(?is)\b(?:src|data-src)\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s"'<>]+))"#
    )

    private static let mediaTypeAttributeRegex = try! NSRegularExpression(
        pattern: #"(?is)\btype\s*=\s*(?:"([^"]+)"|'([^']+)'|([^\s"'<>]+))"#
    )

    private static func normalizedMIMEType(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let main = raw.split(separator: ";", maxSplits: 1).first?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased() ?? ""
        return main.isEmpty ? nil : main
    }

    private static func isAudioMIMEType(_ mime: String) -> Bool {
        mime.hasPrefix("audio/")
    }

    private static func isVideoMIMEType(_ mime: String) -> Bool {
        mime.hasPrefix("video/")
            || isHLSMIMEType(mime)
            || mime == "application/dash+xml"
    }

    private static func isHLSMIMEType(_ mime: String) -> Bool {
        mime == "application/vnd.apple.mpegurl"
            || mime == "application/x-mpegurl"
    }

    private static func detectHLSPlaylistKind(_ payload: String) -> BookSourceKind? {
        guard payload.hasPrefix("#EXTM3U") else { return nil }
        let lower = payload.lowercased()
        let lines = lower.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        let mediaLines = lines.filter { !$0.isEmpty && !$0.hasPrefix("#") }
        let hasAudioSegments = !mediaLines.isEmpty && mediaLines.allSatisfy { line in
            guard let ext = pathExtension(of: line) else { return false }
            return audioExtensions.contains(ext)
        }
        if hasAudioSegments { return .audio }
        if lower.contains("#ext-x-stream-inf") || lower.contains("#extinf") {
            return .video
        }
        return nil
    }

    private static func isExplicitAudioPayload(raw: String, clean: String, baseURL: String) -> Bool {
        // 1. 直接 data:audio/...
        if raw.lowercased().hasPrefix("data:audio/") || clean.lowercased().hasPrefix("data:audio/") {
            return true
        }

        // 2. HTML <audio> 标签（含明确音频源或 type="audio/*"）
        let audioMatches = audioTagRegex.matches(in: raw, range: NSRange(raw.startIndex..., in: raw))
        if !audioMatches.isEmpty {
            let nsRaw = raw as NSString
            for match in audioMatches {
                let snippet = nsRaw.substring(with: match.range)
                let types = extractedAttributeValues(in: snippet, using: mediaTypeAttributeRegex)
                if types.contains(where: { isAudioMIMEType($0.lowercased()) }) {
                    return true
                }
                let srcs = extractedAttributeValues(in: snippet, using: mediaSrcAttributeRegex)
                for src in srcs {
                    if src.lowercased().hasPrefix("data:audio/") { return true }
                    if isAudioURL(src, baseURL: baseURL) { return true }
                    // <audio src="https://..."> 且非普通网页扩展名、非视频扩展名
                    if isPlayableHTTPURL(src, baseURL: baseURL),
                       !hasWebpageExtension(src, baseURL: baseURL),
                       !isVideoURL(src, baseURL: baseURL) {
                        return true
                    }
                }
            }
        }

        // 3. 独立媒体地址 / JSON 媒体描述 / Legado url,{headers}
        for candidate in directMediaCandidates(raw: raw, clean: clean, baseURL: baseURL) {
            if let mime = candidate.mimeType, isAudioMIMEType(mime) {
                return true
            }
            if isAudioURL(candidate.url, baseURL: baseURL) {
                return true
            }
        }

        return false
    }

    private static func isExplicitVideoPayload(raw: String, clean: String, baseURL: String) -> Bool {
        // 1. 直接 data:video/...
        if raw.lowercased().hasPrefix("data:video/") || clean.lowercased().hasPrefix("data:video/") {
            return true
        }

        // 2. HTML <video> 流媒体特征（排除普通 .html 网页与音频流）
        let videoMatches = videoTagRegex.matches(in: raw, range: NSRange(raw.startIndex..., in: raw))
        if !videoMatches.isEmpty {
            let nsRaw = raw as NSString
            for match in videoMatches {
                let snippet = nsRaw.substring(with: match.range)
                let types = extractedAttributeValues(in: snippet, using: mediaTypeAttributeRegex)
                if types.contains(where: { isVideoMIMEType($0.lowercased()) }) {
                    return true
                }
                let srcs = extractedAttributeValues(in: snippet, using: mediaSrcAttributeRegex)
                for src in srcs {
                    if isAudioURL(src, baseURL: baseURL) { continue }
                    if hasWebpageExtension(src, baseURL: baseURL) { continue }
                    if isVideoURL(src, baseURL: baseURL) { return true }
                    if src.lowercased().hasPrefix("data:video/") { return true }
                    if isPlayableHTTPURL(src, baseURL: baseURL) { return true }
                }
            }
        }

        // 3. 独立媒体地址 / JSON 媒体描述 / Legado url,{headers}
        for candidate in directMediaCandidates(raw: raw, clean: clean, baseURL: baseURL) {
            if let mime = candidate.mimeType {
                if isAudioMIMEType(mime) { return false }
                if isVideoMIMEType(mime) { return true }
            }
            if isAudioURL(candidate.url, baseURL: baseURL) {
                return false
            }
            if hasWebpageExtension(candidate.url, baseURL: baseURL) {
                continue
            }
            if isVideoURL(candidate.url, baseURL: baseURL) {
                return true
            }
        }

        return false
    }

    private struct DirectMediaCandidate {
        let url: String
        let mimeType: String?
    }

    private static func directMediaCandidates(raw: String, clean: String, baseURL: String) -> [DirectMediaCandidate] {
        var candidates: [DirectMediaCandidate] = []
        let texts = raw == clean ? [raw] : [raw, clean]

        for text in texts {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { continue }

            // JSON 对象（香色/Legado 媒体接口常见 {"url": "...", "mimeType": "..."}）
            if trimmed.hasPrefix("{"),
               let data = trimmed.data(using: .utf8),
               let dict = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                let mime = normalizedMIMEType(
                    (dict["mimeType"] as? String)
                        ?? (dict["mime"] as? String)
                        ?? (dict["contentType"] as? String)
                        ?? (dict["type"] as? String)
                )
                let urlKeys = ["url", "audioUrl", "audio_url", "videoUrl", "video_url", "playUrl", "play_url", "streamUrl", "stream_url", "src"]
                for key in urlKeys {
                    if let url = dict[key] as? String, !url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        candidates.append(DirectMediaCandidate(url: url.trimmingCharacters(in: .whitespacesAndNewlines), mimeType: mime))
                    }
                }
                if candidates.isEmpty, let mime {
                    candidates.append(DirectMediaCandidate(url: "", mimeType: mime))
                }
                continue
            }

            // 单行/直链格式（含 Legado `url,{"headers":...}` 和 `XBSMediaContent.video` 约定）
            if let item = XBSMediaContent.video(from: trimmed, host: baseURL, syntax: .extended) {
                candidates.append(DirectMediaCandidate(url: item.url, mimeType: nil))
            } else if !trimmed.contains(where: \.isWhitespace) {
                let stripped = LegadoURLOptionSplitter.splitRawURLOptions(trimmed).url
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if isPlayableHTTPURL(stripped, baseURL: baseURL) {
                    candidates.append(DirectMediaCandidate(url: stripped, mimeType: nil))
                }
            }
        }

        return candidates
    }

    private static func isAudioURL(_ rawURL: String, baseURL: String) -> Bool {
        guard let url = resolveHTTPURL(rawURL, baseURL: baseURL) else { return false }
        if let ext = pathExtension(of: url.path), audioExtensions.contains(ext) {
            return true
        }
        return queryIndicatesFormat(url, allowedFormats: audioExtensions, mimePrefix: "audio/")
    }

    private static func isVideoURL(_ rawURL: String, baseURL: String) -> Bool {
        guard let url = resolveHTTPURL(rawURL, baseURL: baseURL) else { return false }
        if let ext = pathExtension(of: url.path) {
            if audioExtensions.contains(ext) || webpageExtensions.contains(ext) || imageExtensions.contains(ext) {
                return false
            }
            if videoExtensions.contains(ext) {
                return true
            }
        }
        return queryIndicatesFormat(url, allowedFormats: videoExtensions, mimePrefix: "video/")
    }

    private static func hasWebpageExtension(_ rawURL: String, baseURL: String) -> Bool {
        guard let url = resolveHTTPURL(rawURL, baseURL: baseURL),
              let ext = pathExtension(of: url.path) else {
            return false
        }
        return webpageExtensions.contains(ext)
    }

    private static func isPlayableHTTPURL(_ rawURL: String, baseURL: String) -> Bool {
        resolveHTTPURL(rawURL, baseURL: baseURL) != nil
    }

    private static func resolveHTTPURL(_ rawURL: String, baseURL: String) -> URL? {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let base = URL(string: baseURL.trimmingCharacters(in: .whitespacesAndNewlines))
        let candidate = URL(string: trimmed, relativeTo: base)?.absoluteURL
            ?? XBSMediaContent.playableURL(trimmed)
        guard let candidate,
              let scheme = candidate.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              candidate.host?.isEmpty == false else {
            return nil
        }
        return candidate
    }

    private static func pathExtension(of pathOrURL: String) -> String? {
        let withoutFragment = pathOrURL.split(separator: "#", maxSplits: 1).first.map(String.init) ?? pathOrURL
        let withoutQuery = withoutFragment.split(separator: "?", maxSplits: 1).first.map(String.init) ?? withoutFragment
        let lastSegment = withoutQuery.split(separator: "/").last.map(String.init) ?? ""
        guard let dot = lastSegment.lastIndex(of: ".") else { return nil }
        let ext = String(lastSegment[lastSegment.index(after: dot)...]).lowercased()
        return ext.isEmpty ? nil : ext
    }

    private static func queryIndicatesFormat(_ url: URL, allowedFormats: Set<String>, mimePrefix: String) -> Bool {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let queryItems = components.queryItems else {
            return false
        }
        for item in queryItems {
            let name = item.name.lowercased()
            let value = (item.value ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !value.isEmpty else { continue }
            if ["format", "ext", "type", "stream", "file"].contains(name) {
                if allowedFormats.contains(value) { return true }
                if let ext = pathExtension(of: value), allowedFormats.contains(ext) { return true }
            }
            if ["mime", "mimetype", "content-type", "content_type", "type"].contains(name) {
                if value.hasPrefix(mimePrefix) { return true }
                if mimePrefix == "video/",
                   (value == "application/vnd.apple.mpegurl" || value == "application/x-mpegurl" || value == "application/dash+xml") {
                    return true
                }
            }
        }
        return false
    }

    private static func extractedAttributeValues(in text: String, using regex: NSRegularExpression) -> [String] {
        let ns = text as NSString
        return regex.matches(in: text, range: NSRange(location: 0, length: ns.length)).compactMap { match in
            for group in 1...3 where group < match.numberOfRanges {
                let range = match.range(at: group)
                if range.location != NSNotFound {
                    let value = ns.substring(with: range)
                        .replacingOccurrences(of: "&amp;", with: "&")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                    if !value.isEmpty { return value }
                }
            }
            return nil
        }
    }

    // MARK: - Comic vs Illustrated Novel Detection

    private struct ComicSignal {
        let isComic: Bool
        let imageCount: Int
    }

    private static func inspectComicSignal(
        raw: String,
        clean: String,
        baseURL: String,
        effectiveTextLength: Int
    ) -> ComicSignal {
        // 1. 明确 XBS 漫画清单标记
        if raw.hasPrefix(XBSKernelService.comicManifestMarker) {
            if case .success(let refs) = ComicImageListExtractor.extract(from: raw, chapterURL: baseURL),
               !refs.isEmpty {
                return ComicSignal(isComic: true, imageCount: refs.count)
            }
        }

        // 2. 明确漫画 JSON 图集结构（{"urls":[...]} / {"images":[...]} / ["https://...jpg", ...]）
        if effectiveTextLength <= 60,
           let galleryCount = explicitJSONImageGalleryCount(raw: raw, baseURL: baseURL),
           galleryCount >= 2 {
            return ComicSignal(isComic: true, imageCount: galleryCount)
        }

        // 3. 纯换行图片直链列表（每行均为图片 URL，无小说正文）
        let plainListSource = raw.isEmpty ? clean : raw
        if effectiveTextLength <= 40,
           let plainImageLineCount = plainImageURLListCount(plainListSource, baseURL: baseURL),
           plainImageLineCount >= 2 {
            return ComicSignal(isComic: true, imageCount: plainImageLineCount)
        }

        // 4. HTML <img> 标签：严格区分插图小说与漫画
        if case .success(let refs) = ComicImageListExtractor.extract(from: raw, chapterURL: baseURL) {
            let contentImages = refs.filter { !isLikelyDecorationImageURL($0.resolvedURL) }
            let count = contentImages.count
            // 几乎无正文文本 + 连续多张漫画图
            if count >= 3 && effectiveTextLength <= 80 && (effectiveTextLength / max(count, 1)) <= 25 {
                return ComicSignal(isComic: true, imageCount: count)
            }
            // 两页短篇/番外纯图（几乎零正文）
            if count == 2 && effectiveTextLength <= 30 {
                return ComicSignal(isComic: true, imageCount: count)
            }
            return ComicSignal(isComic: false, imageCount: count)
        }

        return ComicSignal(isComic: false, imageCount: 0)
    }

    private static func explicitJSONImageGalleryCount(raw: String, baseURL: String) -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) else {
            return nil
        }

        let candidates: [String]
        if let dict = object as? [String: Any] {
            let rawValue = dict["urls"] ?? dict["images"] ?? dict["pages"] ?? dict["imgList"]
            if let list = rawValue as? [String] {
                candidates = list
            } else if let list = rawValue as? [[String: Any]] {
                candidates = list.compactMap { ($0["url"] as? String) ?? ($0["src"] as? String) }
            } else if let joined = rawValue as? String {
                candidates = joined.components(separatedBy: .newlines)
            } else {
                return nil
            }
        } else if let list = object as? [String] {
            candidates = list
        } else if let list = object as? [[String: Any]] {
            candidates = list.compactMap { ($0["url"] as? String) ?? ($0["src"] as? String) }
        } else {
            return nil
        }

        let validImageURLs = candidates
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .filter { isLikelyComicImageReference($0, baseURL: baseURL) }

        guard !validImageURLs.isEmpty else { return nil }
        return validImageURLs.count
    }

    private static func plainImageURLListCount(_ text: String, baseURL: String) -> Int? {
        let lines = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard lines.count >= 2 else { return nil }

        var imageCount = 0
        for line in lines {
            if isLikelyComicImageReference(line, baseURL: baseURL) {
                imageCount += 1
            } else {
                return nil
            }
        }
        return imageCount
    }

    private static func isLikelyComicImageReference(_ raw: String, baseURL: String) -> Bool {
        let lowered = raw.lowercased()
        if lowered.hasPrefix("data:image/") { return true }
        let stripped = LegadoURLOptionSplitter.splitRawURLOptions(raw).url
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = resolveHTTPURL(stripped, baseURL: baseURL) else { return false }
        if isAudioURL(stripped, baseURL: baseURL) || isVideoURL(stripped, baseURL: baseURL) || hasWebpageExtension(stripped, baseURL: baseURL) {
            return false
        }
        if let ext = pathExtension(of: url.path), imageExtensions.contains(ext) {
            return true
        }
        return queryIndicatesFormat(url, allowedFormats: imageExtensions, mimePrefix: "image/")
    }

    private static func isLikelyDecorationImageURL(_ url: String) -> Bool {
        let lower = url.lowercased()
        if lower.hasPrefix("data:image/") { return false }
        let pathOnly = (URLComponents(string: lower)?.path ?? lower)
        let lastComponent = pathOnly.split(separator: "/").last.map(String.init) ?? ""
        let decorationHints = ["favicon", "spacer", "blank.gif", "pixel.gif", "1x1", "emoji", "smiley"]
        return decorationHints.contains { lastComponent.contains($0) }
    }

    // MARK: - Visible Prose & Text Confirmation

    private static let scriptOrStyleBlockRegex = try! NSRegularExpression(
        pattern: #"(?is)<(script|style|noscript)\b[^>]*>.*?</\1>"#
    )
    private static let htmlTagRegex = try! NSRegularExpression(pattern: #"(?is)<[^>]+>"#)
    private static let standaloneURLRegex = try! NSRegularExpression(pattern: #"(?i)https?://[^\s"'<>]+"#)
    private static let htmlEntityRegex = try! NSRegularExpression(pattern: #"&(?:nbsp|amp|lt|gt|quot|apos|#\d+|#x[0-9a-f]+);"#, options: .caseInsensitive)

    private static func extractVisibleProse(raw: String, clean: String) -> String {
        let source: String
        if !clean.isEmpty {
            source = clean
        } else {
            source = raw
        }
        let noScripts = scriptOrStyleBlockRegex.stringByReplacingMatches(
            in: source,
            range: NSRange(source.startIndex..., in: source),
            withTemplate: " "
        )
        let noTags = htmlTagRegex.stringByReplacingMatches(
            in: noScripts,
            range: NSRange(noScripts.startIndex..., in: noScripts),
            withTemplate: " "
        )
        let noURLs = standaloneURLRegex.stringByReplacingMatches(
            in: noTags,
            range: NSRange(noTags.startIndex..., in: noTags),
            withTemplate: " "
        )
        let noEntities = htmlEntityRegex.stringByReplacingMatches(
            in: noURLs,
            range: NSRange(noURLs.startIndex..., in: noURLs),
            withTemplate: " "
        )
        return noEntities
            .replacingOccurrences(of: "\u{FFFC}", with: " ")
            .replacingOccurrences(of: "[图片]", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func compactCharacterCount(_ text: String) -> Int {
        text.unicodeScalars.reduce(into: 0) { count, scalar in
            if !CharacterSet.whitespacesAndNewlines.contains(scalar) {
                count += 1
            }
        }
    }

    private static let prosePunctuation = CharacterSet(charactersIn: "。！？；，、：“”‘’「」『』.!?,;:\"'")

    private static func isConfirmedReadableText(
        visibleProse: String,
        effectiveTextLength: Int,
        chapterURL: String?
    ) -> Bool {
        // 避免把纯 JSON 包装或极短状态提示误判为有效小说正文
        let trimmed = visibleProse.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("{") && trimmed.hasSuffix("}") && effectiveTextLength < 200 {
            return false
        }
        if trimmed.hasPrefix("[") && trimmed.hasSuffix("]") && effectiveTextLength < 200 {
            return false
        }
        if let chapterURL, !chapterURL.isEmpty,
           ReadingDataHealth.isReadableChapterContent(cleanContent: visibleProse, requestedURL: chapterURL) {
            return true
        }
        if effectiveTextLength >= 80 {
            return true
        }
        if effectiveTextLength >= 40,
           visibleProse.rangeOfCharacter(from: prosePunctuation) != nil {
            return true
        }
        return false
    }
}
