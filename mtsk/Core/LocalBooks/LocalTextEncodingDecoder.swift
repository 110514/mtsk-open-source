//
//  LocalTextEncodingDecoder.swift
//  mtsk
//
//  Multi-encoding text & HTML decoder for local TXT and EPUB chapters.
//  Supports UTF-8 (with/without BOM), UTF-16/UTF-32 (with/without BOM),
//  GB18030, Big5-HKSCS, Shift-JIS, EUC-JP, and Windows-1252.
//

import Foundation

enum LocalTextEncodingDecoder {
    struct DecodeResult: Equatable, Sendable {
        let text: String
        let encodingName: String
    }

    struct EncodingOption: Identifiable, Equatable, Sendable {
        let id: String
        let title: String
    }

    static let manualEncodingOptions: [EncodingOption] = [
        .init(id: "UTF-8", title: "UTF-8"),
        .init(id: "GB18030", title: "GB18030（简体中文 / GBK）"),
        .init(id: "Big5", title: "Big5（繁体中文）"),
        .init(id: "UTF-16LE", title: "UTF-16 LE"),
        .init(id: "UTF-16BE", title: "UTF-16 BE"),
        .init(id: "Shift-JIS", title: "Shift-JIS（日文）"),
        .init(id: "EUC-JP", title: "EUC-JP（日文）"),
        .init(id: "Windows-1252", title: "Windows-1252（西欧）")
    ]

    static func bomLength(for data: Data, encodingName: String) -> Int {
        switch encodingName {
        case "UTF-8": return data.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
        case "UTF-16LE": return data.starts(with: [0xFF, 0xFE]) ? 2 : 0
        case "UTF-16BE": return data.starts(with: [0xFE, 0xFF]) ? 2 : 0
        case "UTF-32LE": return data.starts(with: [0xFF, 0xFE, 0x00, 0x00]) ? 4 : 0
        case "UTF-32BE": return data.starts(with: [0x00, 0x00, 0xFE, 0xFF]) ? 4 : 0
        default: return 0
        }
    }

    static func decodeText(_ data: Data, forcedEncodingName: String?) throws -> String {
        guard let forcedEncodingName = forcedEncodingName?.trimmingCharacters(in: .whitespacesAndNewlines),
              !forcedEncodingName.isEmpty else {
            return try decodeText(data)
        }
        guard !data.isEmpty, let encoding = encodingForStream(named: forcedEncodingName) else {
            throw LocalBookImportError.invalid("不支持的文件编码：\(forcedEncodingName)。")
        }
        let skip = bomLength(for: data, encodingName: forcedEncodingName)
        guard let raw = String(data: data.dropFirst(skip), encoding: encoding) else {
            throw LocalBookImportError.invalid("使用 \(forcedEncodingName) 解码失败，该文件可能不是此编码。")
        }
        let text = stripLeadingBOM(raw)
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !text.contains("\0") else {
            throw LocalBookImportError.invalid("使用 \(forcedEncodingName) 解码失败，请尝试切换其他文件编码。")
        }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    static let minimumBig5Evidence = 20
    static let minimumJapaneseKanaEvidence = 12

    private static let gb18030 = cfEncoding(.GB_18030_2000)
    private static let big5 = cfEncoding(.big5_HKSCS_1999)
    private static let shiftJIS = cfEncoding(.shiftJIS)
    private static let eucJP = cfEncoding(.EUC_JP)
    private static let windows1252 = String.Encoding.windowsCP1252

    static var invalidTextError: LocalBookImportError {
        .invalid("TXT 为空或编码不受支持（支持 UTF-8、UTF-16、GB18030、Big5、Shift-JIS、Windows-1252）。")
    }

    static func encodingForStream(named name: String) -> String.Encoding? {
        switch name {
        case "UTF-8": return .utf8
        case "UTF-16LE": return .utf16LittleEndian
        case "UTF-16BE": return .utf16BigEndian
        case "UTF-32LE": return .utf32LittleEndian
        case "UTF-32BE": return .utf32BigEndian
        case "GB18030": return gb18030
        case "Big5": return big5
        case "Shift-JIS": return shiftJIS
        case "EUC-JP": return eucJP
        case "Windows-1252": return windows1252
        default: return nil
        }
    }

    static func guessLegacyStreamEncoding(_ sample: Data) -> String.Encoding? {
        guard !sample.isEmpty, !sample.contains(0),
              let result = decodeLegacyScored(sample, sampleOnly: true) else { return nil }
        return encodingForStream(named: result.encodingName)
    }

    private static func cfEncoding(_ value: CFStringEncodings) -> String.Encoding {
        String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(value.rawValue)))
    }

    /// Decode raw TXT bytes into normalized `\n` text.
    static func decodeText(_ data: Data) throws -> String {
        guard !data.isEmpty else {
            throw invalidTextError
        }
        guard let decoded = decode(data, declaredCharset: nil) else {
            throw invalidTextError
        }
        let text = decoded.text
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !text.contains("\0") else {
            throw invalidTextError
        }
        return text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    /// Decode EPUB/HTML chapter bytes using declared charset hints first, then fallback heuristics.
    static func decodeHTML(_ data: Data) -> String? {
        guard !data.isEmpty else { return nil }
        let hint = extractDeclaredCharset(from: data)
        return decode(data, declaredCharset: hint)?.text
    }

    static func decode(_ data: Data, declaredCharset: String? = nil) -> DecodeResult? {
        guard !data.isEmpty else { return nil }

        // Check UTF-32 before UTF-16 because UTF-32LE starts with FF FE 00 00.
        if data.starts(with: [0xFF, 0xFE, 0x00, 0x00]),
           let text = String(data: data.dropFirst(4), encoding: .utf32LittleEndian) {
            return DecodeResult(text: stripLeadingBOM(text), encodingName: "UTF-32LE")
        }
        if data.starts(with: [0x00, 0x00, 0xFE, 0xFF]),
           let text = String(data: data.dropFirst(4), encoding: .utf32BigEndian) {
            return DecodeResult(text: stripLeadingBOM(text), encodingName: "UTF-32BE")
        }
        if data.starts(with: [0xEF, 0xBB, 0xBF]),
           let text = String(data: data.dropFirst(3), encoding: .utf8) {
            return DecodeResult(text: stripLeadingBOM(text), encodingName: "UTF-8")
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]),
           let text = String(data: data, encoding: .utf16) {
            return DecodeResult(text: stripLeadingBOM(text), encodingName: "UTF-16")
        }

        // A BOM has priority over the document declaration, which in turn precedes guessing.
        if let declaredCharset, let encoding = encodingFromIANAName(declaredCharset),
           let text = String(data: data, encoding: encoding), !text.contains("\0"), isPlausibleDecodedText(text) {
            return DecodeResult(text: stripLeadingBOM(text), encodingName: declaredCharset.uppercased())
        }
        if data.contains(0) {
            return decodeBOMlessUTF32(data) ?? decodeBOMlessUTF16(data)
        }
        if let utf8 = String(data: data, encoding: .utf8) {
            return DecodeResult(text: stripLeadingBOM(utf8), encodingName: "UTF-8")
        }

        return decodeLegacyScored(data)
    }

    // MARK: - BOM-less UTF-16 and UTF-32

    private static func decodeBOMlessUTF32(_ data: Data) -> DecodeResult? {
        guard data.count >= 4, data.count.isMultiple(of: 4) else { return nil }
        let sample = Array(data.prefix(4096))
        for (encoding, highByte, name) in [(String.Encoding.utf32LittleEndian, 3, "UTF-32LE"), (.utf32BigEndian, 0, "UTF-32BE")] {
            guard stride(from: highByte, to: sample.count, by: 4).allSatisfy({ sample[$0] == 0 }),
                  let text = String(data: data, encoding: encoding), !text.contains("\0"), isPlausibleDecodedText(text) else { continue }
            return DecodeResult(text: text, encodingName: name)
        }
        return nil
    }

    private static func decodeBOMlessUTF16(_ data: Data) -> DecodeResult? {
        guard data.count >= 4, data.count % 2 == 0 else { return nil }
        let sampleLength = min(data.count, 4096) - (min(data.count, 4096) % 2)
        guard sampleLength >= 4 else { return nil }

        var evenNuls = 0
        var oddNuls = 0
        let pairs = sampleLength / 2
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            for i in 0..<pairs {
                if ptr[i * 2] == 0 { evenNuls += 1 }
                if ptr[i * 2 + 1] == 0 { oddNuls += 1 }
            }
        }

        let evenRatio = Double(evenNuls) / Double(pairs)
        let oddRatio = Double(oddNuls) / Double(pairs)

        // UTF-16LE has NULs in odd byte slots for ASCII/Latin; UTF-16BE has NULs in even byte slots.
        if oddRatio >= 0.25, evenRatio < 0.05,
           let text = String(data: data, encoding: .utf16LittleEndian),
           !text.contains("\0"),
           isPlausibleDecodedText(text) {
            return DecodeResult(text: stripLeadingBOM(text), encodingName: "UTF-16LE")
        }
        if evenRatio >= 0.25, oddRatio < 0.05,
           let text = String(data: data, encoding: .utf16BigEndian),
           !text.contains("\0"),
           isPlausibleDecodedText(text) {
            return DecodeResult(text: stripLeadingBOM(text), encodingName: "UTF-16BE")
        }
        return nil
    }

    // MARK: - Legacy Scored Fallback

    private static func decodeLegacyScored(_ data: Data, sampleOnly: Bool = false) -> DecodeResult? {
        // A large book can be tens of MB. Score bounded samples, then materialize the chosen text.
        let sample = data.prefix(64 * 1024)
        let isSample = sample.count < data.count
        func sampleText(_ encoding: String.Encoding) -> String? {
            // The sample may end in the middle of a multibyte character.
            let maximumTrim = isSample || sampleOnly ? min(3, sample.count - 1) : 0
            for trim in 0...maximumTrim {
                if let text = String(data: sample.dropLast(trim), encoding: encoding) { return text }
            }
            return nil
        }
        func decoded(_ sampleText: String?, _ encoding: String.Encoding, _ name: String) -> DecodeResult? {
            guard let sampleText, isPlausibleDecodedText(sampleText),
                  let text = isSample && !sampleOnly ? String(data: data, encoding: encoding) : sampleText else { return nil }
            return DecodeResult(text: text, encodingName: name)
        }
        let gbText = sampleText(gb18030)
        let big5Text = sampleText(big5)
        let sjisText = sampleText(shiftJIS)
        let eucJPText = sampleText(eucJP)
        let win1252Text = sampleText(windows1252)

        let gbStats = gbText.map { commonChineseStats($0) } ?? (hits: 0, ratio: 0.0)
        let big5Stats = big5Text.map { commonChineseStats($0) } ?? (hits: 0, ratio: 0.0)

        // Check Windows-1252 for Western/English texts containing smart quotes/dashes (0x80...0x9F)
        // that GB18030 would otherwise misread as garbled double-byte characters.
        if let win1252Text, isLikelyWindows1252Western(data: data, text: win1252Text),
           gbStats.ratio < 0.05, big5Stats.ratio < 0.05,
           let result = decoded(win1252Text, windows1252, "Windows-1252") {
            return result
        }

        // Check Japanese (Shift-JIS / EUC-JP) when Kana presence clearly outweighs Chinese decodings.
        let sjisKana = sjisText.map { japaneseKanaStats($0) } ?? (hits: 0, ratio: 0.0)
        let eucKana = eucJPText.map { japaneseKanaStats($0) } ?? (hits: 0, ratio: 0.0)
        let bestChineseRatio = max(gbStats.ratio, big5Stats.ratio)

        if let sjisText, sjisKana.hits >= minimumJapaneseKanaEvidence,
           sjisKana.ratio >= 0.08, sjisKana.ratio >= eucKana.ratio,
           sjisKana.ratio > bestChineseRatio * 0.5 || bestChineseRatio < 0.15,
           let result = decoded(sjisText, shiftJIS, "Shift-JIS") {
            return result
        }
        if let eucJPText, eucKana.hits >= minimumJapaneseKanaEvidence,
           eucKana.ratio >= 0.08,
           eucKana.ratio > bestChineseRatio * 0.5 || bestChineseRatio < 0.15,
           let result = decoded(eucJPText, eucJP, "EUC-JP") {
            return result
        }

        // Preserve existing Big5 vs GB18030 disambiguation
        if gbText == nil || (big5Stats.hits >= minimumBig5Evidence && big5Stats.ratio >= 0.05 && big5Stats.ratio > gbStats.ratio * 1.5),
           let result = decoded(big5Text, big5, "Big5") { return result }
        return decoded(gbText, gb18030, "GB18030") ?? decoded(big5Text, big5, "Big5")
            ?? decoded(sjisText, shiftJIS, "Shift-JIS") ?? decoded(eucJPText, eucJP, "EUC-JP")
            ?? decoded(win1252Text, windows1252, "Windows-1252")
    }

    // MARK: - HTML Charset Extraction

    static func extractDeclaredCharset(from data: Data) -> String? {
        let prefix = data.prefix(2048)
        guard let head = String(bytes: prefix, encoding: .ascii) ?? String(bytes: prefix, encoding: .isoLatin1) else {
            return nil
        }
        let patterns = [
            #"<\?xml\s+[^?>]*?\bencoding\s*=\s*["']([A-Za-z0-9._-]+)["']"#,
            #"<meta\s+[^>]*?\bcharset\s*=\s*["']?([A-Za-z0-9._-]+)["']?"#
        ]
        let nsHead = head as NSString
        let range = NSRange(location: 0, length: nsHead.length)
        for pattern in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
               let match = regex.firstMatch(in: head, options: [], range: range),
               match.numberOfRanges > 1 {
                let value = nsHead.substring(with: match.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty { return value }
            }
        }
        return nil
    }

    private static func encodingFromIANAName(_ name: String) -> String.Encoding? {
        let cfEnc = CFStringConvertIANACharSetNameToEncoding(name as CFString)
        guard cfEnc != kCFStringEncodingInvalidId else { return nil }
        return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(cfEnc))
    }

    private static func stripLeadingBOM(_ text: String) -> String {
        text.hasPrefix("\u{FEFF}") ? String(text.dropFirst()) : text
    }

    // MARK: - Character Statistics

    private static func isPlausibleDecodedText(_ text: String) -> Bool {
        var total = 0
        var bad = 0
        for scalar in text.unicodeScalars.prefix(4096) {
            total += 1
            if scalar == "\u{FFFD}" || (scalar.value < 0x20 && scalar != "\n" && scalar != "\r" && scalar != "\t") {
                bad += 1
            }
        }
        return total > 0 && Double(bad) / Double(total) < 0.05
    }

    private static func isLikelyWindows1252Western(data: Data, text: String) -> Bool {
        // Must actually have non-ASCII bytes and high proportion of Latin letters + Western punctuation.
        let sampleBytes = data.prefix(8192)
        let highByteCount = sampleBytes.reduce(0) { $0 + ($1 >= 0x80 ? 1 : 0) }
        guard highByteCount > 0 else { return false }
        let highRatio = Double(highByteCount) / Double(max(sampleBytes.count, 1))
        // Typical English/Western text with curly quotes/accents has a low proportion of high bytes.
        guard highRatio <= 0.25 else { return false }

        var total = 0
        var western = 0
        var letters = 0
        for scalar in text.unicodeScalars.prefix(8192) {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            total += 1
            let v = scalar.value
            if (0x20...0x7E).contains(v) || (0xA0...0xFF).contains(v)
                || (0x2013...0x2026).contains(v) || v == 0x20AC || v == 0x2122 {
                western += 1
            }
            if (0x41...0x5A).contains(v) || (0x61...0x7A).contains(v) {
                letters += 1
            }
        }
        guard total >= 8 else { return false }
        return Double(western) / Double(total) >= 0.95 && Double(letters) / Double(total) >= 0.45
    }

    static func japaneseKanaStats(_ text: String) -> (hits: Int, ratio: Double) {
        var total = 0
        var hits = 0
        for scalar in text.unicodeScalars {
            if CharacterSet.whitespacesAndNewlines.contains(scalar) { continue }
            total += 1
            let v = scalar.value
            if (0x3041...0x3096).contains(v) || (0x30A1...0x30FA).contains(v) {
                hits += 1
            }
            if total >= 20_000 { break }
        }
        return (hits, total == 0 ? 0 : Double(hits) / Double(total))
    }

    /// 前 20000 个非空白字符里，常用汉字（简繁两套）与全角标点的个数与占比。
    static func commonChineseStats(_ text: String) -> (hits: Int, ratio: Double) {
        var total = 0, hits = 0
        for character in text where !character.isWhitespace {
            total += 1
            if commonChineseCharacters.contains(character) { hits += 1 }
            if total >= 20_000 { break }
        }
        return (hits, total == 0 ? 0 : Double(hits) / Double(total))
    }

    private static let commonChineseCharacters = Set(
        "，。！？：；、「」『』“”…—（）" +
        "的一是不了人我在有他这個个们們中来來上大为為和国國地到以说說时時要就出会會可也你对對生能而子那得于於着著下自之年过過发發后後作里裡用道行所然家种種事成方多经經么麼去法学學如都同现現当當没沒动動面起看定天分还還进進好小部其些主样樣理心她本前开開但因只从從想实實日者意无無力它与與长長把机機十民第此已工使情明性知全三又关關点點正业業外将將两兩高间間由问問很最重并並物手应應向头頭文体體见見被利什二等产產或新己话話回特代内內信表化老给給世位次度门門任常先海通教儿兒原东東声聲提立及比员員解水名真论論处處走义義各入几幾口认認条條平气氣题題活更别別打女变變四神总總何电電数數安少报報才结結反受目太量再感建做接必场場件计計管期直命山金指许許统統区區保至形社便空决決治展马馬书書非则則听聽白却卻界达達光放强強即像难難且思王象完设設色路记記南品住告类類求据據程北边邊死张張该該交规規万萬取拉格望觉覺领領共确確传傳师師清今切让讓识識候带帶导導争爭运運笑飞飛风風步改收根造言联聯持组組每车車亲親极極林服快办辦往元士证證近失转轉夫令始怎呢存未远遠叫单單影具爱愛击擊流备備兵连連调調深算团團百需花华華城级級整离離况況请請际際约約示复復息似火断斷满滿视視消越容照须須九增写寫称稱八功吗嗎包片史乎查轻輕易早曾除找装裝显顯吧阿李标標谈談吃图圖念六引历歷首医醫突专專费費号號另周较較注语語仅僅考落青随隨选選武红紅响響虽雖推势勢希古众眾房半节節土投某黑维維敌敵致陈陳足态態护護七兴興派孩验驗责責星够夠章音跟底站严嚴巴例族续續留讲講终終答紧緊黄黃绝絕奇察母京段依群故按河米围圍江害斗双雙客纪紀举舉杀殺父苏蘇低朝友诉訴止细細愿願千值仍男钱錢破网網热熱助倒坐帝船脸臉速刻乐樂否刚剛毛状狀甚独獨般怕弹彈苦假久错錯印晚试試拿脑腦谁誰阳陽若哪微送急血惊驚伤傷夜初喜卫衛食险險待习習居欢歡雷警龙龍树樹疑层層冷冲衝竟室异異激汉漢村罪静靜退衣您余餘痛差灵靈角皮挥揮胜勝降沉坚堅善妈媽读讀啊超压壓买買皇养養怀懷乱亂追帮幫佛岁歲怪香田铁鐵左右穿背阵陣草脚腳恶惡块塊顿頓敢守酒岛島烈哥靠宝寶座景顾顧弟登互慢换換闻聞危忙暗姐坏壞丽麗良升临臨亮露永呼味掉鱼魚杂雜误誤钟鐘伙剑劍门們师兄姑娘公主宫宮殿仙魔妖修炼煉"
    )
}
