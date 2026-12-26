import Foundation
import Testing
@testable import mtsk

@Suite("Local TXT chapter rule set and catalog")
struct LocalTXTChapterCatalogTests {
    private func makeTempTXT(_ content: String, name: String = "book.txt") throws -> (dir: URL, file: URL) {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("txt-catalog-test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let file = dir.appendingPathComponent(name)
        try Data(content.utf8).write(to: file)
        return (dir, file)
    }

    private func matches(_ rule: LocalTXTChapterRule, line: String) throws -> Bool {
        let regex = try NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive])
        let range = NSRange(line.startIndex..., in: line)
        return regex.firstMatch(in: line, options: [], range: range)?.range.length ?? 0 > 0
    }

    @Test func allBuiltinRulesCompileWithCaseInsensitiveICU() throws {
        for rule in LocalTXTChapterRuleSet.presets {
            _ = try NSRegularExpression(pattern: rule.pattern, options: [.caseInsensitive])
        }
    }

    @Test func defaultRuleFiltersNarrativeFalsePositivesAndMatchesRealHeadings() throws {
        let rule = LocalTXTChapterRuleSet.defaultRule
        for falsePositive in [
            "第一次看到这个章节",
            "第二天他回到家里",
            "第一部手机卖了三千块。",
            "第一章就这么结束了，真意外。"
        ] {
            #expect(try !matches(rule, line: falsePositive), "不应误匹配：\(falsePositive)")
        }

        for heading in [
            "第一章 初遇",
            "第2章开始",
            "正文 第一卷 第一章 崛起",
            "序章 往事",
            "番外一 日常",
            "Chapter 1: Beginning"
        ] {
            #expect(try matches(rule, line: heading), "应匹配章节标题：\(heading)")
        }
    }

    @Test func presetRulesMatchExpectedHeadingFormats() throws {
        func rule(_ id: String) throws -> LocalTXTChapterRule {
            try #require(LocalTXTChapterRuleSet.presets.first { $0.id == id })
        }

        #expect(try matches(rule("builtin.bracketed.cn"), line: "【第一章 初遇】"))
        #expect(try matches(rule("builtin.bracketed.cn"), line: "《第三回》"))
        #expect(try matches(rule("builtin.english.book"), line: "CHAPTER XII"))
        #expect(try matches(rule("builtin.english.book"), line: "Part 2"))
        #expect(try matches(rule("builtin.english.book"), line: "Prologue"))
        #expect(try matches(rule("builtin.japanese.ln"), line: "第1話 始まり"))
        #expect(try matches(rule("builtin.japanese.ln"), line: "プロローグ"))
        #expect(try matches(rule("builtin.markdown.heading"), line: "# 第一章 标题"))
        #expect(try matches(rule("builtin.markdown.heading"), line: "## 节标题"))
        #expect(try matches(rule("builtin.flexible.cn"), line: "卷一 青云"))
        #expect(try matches(rule("builtin.flexible.cn"), line: "第1-2章 合并"))
        #expect(try matches(rule("builtin.symbol.heading"), line: "◆ 第一章"))
        #expect(try matches(rule("builtin.symbol.heading"), line: "=== 序幕 ==="))
        #expect(try matches(rule("builtin.cn.numeric"), line: "一、开端"))
        #expect(try matches(rule("builtin.cn.numeric"), line: "（三）转折"))
        #expect(try matches(rule("builtin.numeric.prefix"), line: "1. 标题"))
        #expect(try matches(rule("builtin.numeric.prefix"), line: "001 标题"))
    }

    @Test func detectorPrefersChineseChaptersOverInBodyNumberedLists() throws {
        let body = String(repeating: "这是一段用来模拟正常小说正文的文字，长度足够支撑章节识别评分。", count: 12)
        let text = """
        第一章 初遇
        \(body)
        1. 第一点
        2. 第二点
        3. 第三点
        \(body)

        第二章 再逢
        \(body)

        第三章 别离
        \(body)
        """
        let best = try #require(LocalTXTChapterRuleDetector.detectBest(in: text))
        #expect(best.rule.id == LocalTXTChapterRuleSet.defaultRule.id)
    }

    @Test func detectorSelectsMatchingPresetAndRejectsChapterlessEssay() throws {
        let body = String(repeating: "这是一段足够长的正文内容，用来测试不同目录格式的自动嗅探。", count: 10)
        let bracketed = (1...3).map { "【第\($0)章 标题\($0)】\n\(body)" }.joined(separator: "\n\n")
        #expect(LocalTXTChapterRuleDetector.detectBest(in: bracketed)?.rule.id == "builtin.bracketed.cn")

        let englishBody = String(repeating: "This paragraph represents normal narrative prose inside an English chapter. ", count: 10)
        let english = """
        Prologue
        \(englishBody)

        Part 1
        \(englishBody)

        Chapter XII: Journey
        \(englishBody)
        """
        #expect(LocalTXTChapterRuleDetector.detectBest(in: english)?.rule.id == "builtin.english.book")

        let markdown = (1...3).map { "# Section \($0)\n\(body)" }.joined(separator: "\n\n")
        #expect(LocalTXTChapterRuleDetector.detectBest(in: markdown)?.rule.id == "builtin.markdown.heading")

        let numeric = (1...3).map { "\($0). 小节标题\n\(body)" }.joined(separator: "\n\n")
        #expect(LocalTXTChapterRuleDetector.detectBest(in: numeric)?.rule.id == "builtin.numeric.prefix")

        let essay = String(repeating: "这是一篇没有分章标题的连续散文，只包含自然段落与日常叙述。", count: 25)
        #expect(LocalTXTChapterRuleDetector.detectBest(in: essay) == nil)
    }

    @Test func catalogCombinesAdjacentVolumeHeadingAndSkipsInlineTOC() throws {
        let volumeText = """
        第一卷 崛起

        第一章 初遇
        这是第一章的正文内容。

        第二章 启程
        这是第二章的正文内容。
        """
        let volumeFixture = try makeTempTXT(volumeText)
        defer { try? FileManager.default.removeItem(at: volumeFixture.dir) }
        let volumeCatalog = try LocalTXTChapterCatalog.build(from: volumeFixture.file)
        #expect(volumeCatalog.chapters.map(\.title) == ["第一卷 崛起 · 第一章 初遇", "第二章 启程"])
        #expect(volumeCatalog.chapters.map(\.volumeTitle) == ["第一卷 崛起", "第一卷 崛起"])

        let multiVolumeText = """
        第一卷 崛起

        第一章 初遇
        正文一。

        第二章 启程
        正文二。

        第二卷 破局

        第三章 新篇
        正文三。

        第四章 归途
        正文四。
        """
        let multiVolumeFixture = try makeTempTXT(multiVolumeText)
        defer { try? FileManager.default.removeItem(at: multiVolumeFixture.dir) }
        let multiVolumeCatalog = try LocalTXTChapterCatalog.build(from: multiVolumeFixture.file)
        #expect(multiVolumeCatalog.chapters.map(\.volumeTitle) == ["第一卷 崛起", "第一卷 崛起", "第二卷 破局", "第二卷 破局"])

        let tocText = """
        第一章 A
        第二章 B
        第三章 C

        第一章 A
        第一章真正的正文。

        第二章 B
        第二章真正的正文。
        """
        let tocFixture = try makeTempTXT(tocText)
        defer { try? FileManager.default.removeItem(at: tocFixture.dir) }
        let tocCatalog = try LocalTXTChapterCatalog.build(from: tocFixture.file)
        #expect(tocCatalog.chapters.map(\.title) == ["第一章 A", "第二章 B"])
        #expect(tocCatalog.chapters.map(\.volumeTitle) == [nil, nil])
    }

    @Test func overlongChapterContinuationPreservesTitleWhileChapterlessKeepsGenericLabel() throws {
        let longBody = String(repeating: "长", count: 17_000)
        let chaptered = try makeTempTXT("第一章 长章\n\(longBody)\n")
        defer { try? FileManager.default.removeItem(at: chaptered.dir) }
        let chapteredCatalog = try LocalTXTChapterCatalog.build(from: chaptered.file)
        #expect(chapteredCatalog.chapters.count >= 2)
        #expect(chapteredCatalog.chapters[0].title == "第一章 长章")
        #expect(chapteredCatalog.chapters[1].title == "第一章 长章（续 2）")

        let plain = try makeTempTXT(longBody)
        defer { try? FileManager.default.removeItem(at: plain.dir) }
        let plainCatalog = try LocalTXTChapterCatalog.build(from: plain.file)
        #expect(plainCatalog.chapters.count >= 2)
        #expect(plainCatalog.chapters[0].title == "正文")
        #expect(plainCatalog.chapters[1].title == "正文 · 2")
        #expect(plainCatalog.appliedPattern == nil)
    }

    @Test func titleNormalizationAndReplacementTemplateWork() throws {
        let text = "\u{FEFF}  第一章\u{00A0}　  初遇  \n正文内容。"
        let fixture = try makeTempTXT(text)
        defer { try? FileManager.default.removeItem(at: fixture.dir) }

        let normalized = try LocalTXTChapterCatalog.build(from: fixture.file)
        #expect(normalized.chapters.map(\.title) == ["第一章 初遇"])

        let replaced = try LocalTXTChapterCatalog.build(
            from: fixture.file,
            pattern: #"^[ \t　]*(第[一二三]+章)[ \t\u00A0　]+(.+)$"#,
            replacement: "$1 - $2",
            requireMatches: true
        )
        #expect(replaced.chapters.map(\.title) == ["第一章 - 初遇"])
        #expect(replaced.appliedReplacement == "$1 - $2")
    }

    @MainActor
    @Test func buildAutoAndLibraryImportPersistAppliedPatternAndKeepNilOnFallback() async throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-txt-auto-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)

        let body = String(repeating: "这是足够长的示例正文，用于验证自动规则嗅探与持久化。", count: 10)
        let bracketedFile = root.appendingPathComponent("bracketed.txt")
        let bracketedText = (1...3).map { "【第\($0)章 标题\($0)】\n\(body)" }.joined(separator: "\n\n")
        try Data(bracketedText.utf8).write(to: bracketedFile)

        let plainFile = root.appendingPathComponent("plain.txt")
        try Data(String(repeating: "没有章节标题的纯文本散文内容。", count: 20).utf8).write(to: plainFile)

        let library = LocalBookLibrary(rootURL: root.appendingPathComponent("Library", isDirectory: true))
        await library.load()
        try await library.importFile(bracketedFile)
        try await library.importFile(plainFile)

        let bracketedBook = try #require(library.books.first { $0.title == "bracketed" })
        let expectedPattern = try #require(LocalTXTChapterRuleSet.presets.first { $0.id == "builtin.bracketed.cn" }?.pattern)
        #expect(bracketedBook.txtChapterPattern == expectedPattern)
        #expect(bracketedBook.chapters.count == 3)

        let plainBook = try #require(library.books.first { $0.title == "plain" })
        #expect(plainBook.txtChapterPattern == nil)
    }

    @Test func ruleImportSupportsLegadoFieldsAndPatternFallback() throws {
        let payload = """
        [
            {"name": "有效规则", "rule": "^第\\\\d+章$", "example": "第1章", "enable": true},
            {"name": "备用键名", "pattern": "^# .+$", "example": "# 标题", "replacement": "$0"},
            {"name": "已停用", "rule": "^第.+回$", "enable": false},
            {"name": "非法正则", "rule": "[unclosed"}
        ]
        """
        let decoded = try LocalTXTChapterRuleImport.decode(Data(payload.utf8))
        #expect(decoded.rules.count == 2)
        #expect(decoded.skippedCount == 2)
        #expect(decoded.rules[0].name == "有效规则")
        #expect(decoded.rules[0].example == "第1章")
        #expect(decoded.rules[1].pattern == "^# .+$")
        #expect(decoded.rules[1].example == "# 标题")
        #expect(decoded.rules[1].replacement == "$0")
    }

    @MainActor
    @Test func forcedEncodingDecodeAndRebuildPersistEncodingName() async throws {
        let gb18030 = try #require(LocalTextEncodingDecoder.encodingForStream(named: "GB18030"))
        let content = "第一章 江湖初见\n少年背着长剑走出青山。\n\n第二章 风雨夜\n客栈灯火摇曳。"
        let rawGBBytes = try #require(content.data(using: gb18030))

        #expect(throws: (any Error).self) {
            _ = try LocalTextEncodingDecoder.decodeText(rawGBBytes, forcedEncodingName: "UTF-8")
        }
        let decoded = try LocalTextEncodingDecoder.decodeText(rawGBBytes, forcedEncodingName: "GB18030")
        #expect(decoded.contains("第一章 江湖初见"))

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-txt-enc-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("gb.txt")
        try rawGBBytes.write(to: source)

        let library = LocalBookLibrary(rootURL: root.appendingPathComponent("Library", isDirectory: true))
        await library.load()
        try await library.importFile(source)
        let book = try #require(library.books.first)
        try await library.rebuildTXTChapters(
            id: book.id,
            pattern: LocalTXTChapterRuleSet.defaultRule.pattern,
            encodingName: "GB18030"
        )
        let updated = try #require(library.books.first { $0.id == book.id })
        #expect(updated.txtEncodingName == "GB18030")
        #expect(updated.chapters.map(\.title) == ["第一章 江湖初见", "第二章 风雨夜"])
    }

    @MainActor
    @Test func metadataExtractorCleansFilenameAndExtractsHeaderAuthorAndIntro() async throws {
        let body = """
        剑来
        作者：烽火戏诸侯
        内容简介：大千世界，无奇不有。
        我陈平安，唯有一剑，可搬山，倒海，降妖，镇魔。

        第一章 惊蛰
        二月二，龙抬头。
        """
        let extracted = LocalTXTMetadataExtractor.extract(
            filenameTitle: "《剑来》全本精校版",
            sampleText: body,
            firstChapterUTF16Offset: (body as NSString).range(of: "第一章").location
        )
        #expect(extracted.title == "剑来")
        #expect(extracted.author == "烽火戏诸侯")
        #expect(extracted.introduction?.contains("我陈平安，唯有一剑") == true)
        #expect(extracted.introduction?.contains("二月二") == false)

        let bracketAuthor = LocalTXTMetadataExtractor.extract(
            filenameTitle: "[烽火戏诸侯]雪中悍刀行",
            sampleText: "第一章 庙堂\n正文。"
        )
        #expect(bracketAuthor.title == "雪中悍刀行")
        #expect(bracketAuthor.author == "烽火戏诸侯")

        let bracketTag = LocalTXTMetadataExtractor.extract(
            filenameTitle: "[完结]雪中悍刀行",
            sampleText: "第一章 庙堂\n正文。"
        )
        #expect(bracketTag.title == "雪中悍刀行")
        #expect(bracketTag.author == "")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("local-txt-meta-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("《剑来》全本精校版.txt")
        try Data(body.utf8).write(to: source)

        let restoreLib = LocalBookLibrary(rootURL: root.appendingPathComponent("RestoreLib", isDirectory: true))
        await restoreLib.load()
        try await restoreLib.importFile(source, forBackupRestore: true, fallbackTitle: "原始标题")
        let restored = try #require(restoreLib.books.first)
        #expect(restored.title == "原始标题")
        #expect(restored.author == "")
    }

    @MainActor
    @Test func customRuleStorePersistsDeduplicatesAndParticipatesInBuildAuto() throws {
        let suiteName = "txt-custom-rules-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = LocalTXTCustomRuleStore(defaults: defaults)
        let pattern = #"^@@\s*(.+)$"#
        let saved = try store.save(name: "双@标题", pattern: pattern, replacement: "$1", example: "@@ 序幕")
        _ = try store.save(name: "双@标题-更新", pattern: pattern, replacement: "$1")
        #expect(store.rules.count == 1)
        #expect(store.rules.first?.name == "双@标题-更新")

        let reloaded = LocalTXTCustomRuleStore(defaults: defaults)
        #expect(reloaded.rules.count == 1)

        reloaded.setEnabled(id: saved.id, isEnabled: false)
        #expect(!LocalTXTCustomRuleStore.effectiveRuleCatalog(defaults: defaults).contains { $0.id == saved.id })
        reloaded.setEnabled(id: saved.id, isEnabled: true)

        let body = String(repeating: "自定义章节格式的正文段落内容。", count: 15)
        let text = "@@ 第一节 启航\n\(body)\n\n@@ 第二节 远行\n\(body)\n\n@@ 第三节 归来\n\(body)\n"
        let fixture = try makeTempTXT(text)
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let catalog = try LocalTXTChapterCatalog.buildAutoWithSample(
            from: fixture.file,
            rules: LocalTXTCustomRuleStore.effectiveRuleCatalog(defaults: defaults)
        ).catalog
        #expect(catalog.chapters.map(\.title) == ["第一节 启航", "第二节 远行", "第三节 归来"])
        #expect(catalog.matchedRuleID == saved.id)

        let imported = try LocalTXTChapterRuleImport.decode(Data(####"[{"name":"井号","rule":"^### .+$","example":"### 节"}]"####.utf8))
        #expect(reloaded.importRules(imported.rules) == 1)
        reloaded.remove(id: saved.id)
        #expect(reloaded.rules.count == 1)
        let remainingID = try #require(reloaded.rules.first?.id)
        reloaded.remove(id: remainingID)
        #expect(reloaded.rules.isEmpty)
    }

    @Test func metadataExtractorRespectsGuillemetSuffixAndFirstHeadingOffset() throws {
        #expect(LocalTXTMetadataExtractor.extract(filenameTitle: "《剑来》全本", sampleText: "").title == "剑来")
        #expect(LocalTXTMetadataExtractor.extract(filenameTitle: "《剑来》全本精校版", sampleText: "").title == "剑来")
        #expect(LocalTXTMetadataExtractor.extract(filenameTitle: "《剑来》番外篇之陈平安", sampleText: "").title == "《剑来》番外篇之陈平安")

        let chapterBody = String(repeating: "少年背着长剑走出山门，迎着清晨的山风踏上远行之路。", count: 5)
        let bracketText = """
        作者：张三
        简介：这是一本关于江湖的小说。

        【第一章 初遇】
        \(chapterBody)
        """
        let fixture = try makeTempTXT(bracketText)
        defer { try? FileManager.default.removeItem(at: fixture.dir) }
        let catalog = try LocalTXTChapterCatalog.buildAutoWithSample(from: fixture.file).catalog
        let firstOffset = try #require(catalog.firstHeadingUTF16Offset)
        let meta = LocalTXTMetadataExtractor.extract(
            filenameTitle: "江湖录",
            sampleText: bracketText,
            firstChapterUTF16Offset: firstOffset
        )
        #expect(meta.author == "张三")
        #expect(meta.introduction == "这是一本关于江湖的小说。")
        #expect(meta.introduction?.contains("走出山门") == false)
    }

    @Test func metadataExtractorHandlesChenYuanAndHighFrequencyPatterns() {
        let chenYuanHeader = """
        ==========================================================
        更多精校小说尽在知轩藏书下载：http://example.invalid/
        ==========================================================
        尘缘 作者：烟雨江南

        内容简介：
        　　仙界天河边的一块青石，得以脱却石体，修成仙胎。

        序章
        正文内容。
        """
        let chenYuan = LocalTXTMetadataExtractor.extract(
            filenameTitle: "《尘缘》（校对版全本）作者：烟雨江南 2",
            sampleText: chenYuanHeader
        )
        #expect(chenYuan.title == "尘缘")
        #expect(chenYuan.author == "烟雨江南")
        #expect(chenYuan.introduction?.contains("仙界天河边的一块青石") == true)
        #expect(chenYuan.introduction?.contains("序章") == false)

        let bracketAuthor = LocalTXTMetadataExtractor.extract(filenameTitle: "《庆余年》(猫腻著) (1)", sampleText: "")
        #expect(bracketAuthor.title == "庆余年")
        #expect(bracketAuthor.author == "猫腻")

        let byAuthor = LocalTXTMetadataExtractor.extract(filenameTitle: "《庆余年》by 猫腻 2", sampleText: "")
        #expect(byAuthor.title == "庆余年")
        #expect(byAuthor.author == "猫腻")

        let suffixZhu = LocalTXTMetadataExtractor.extract(filenameTitle: "诡秘之主 - 爱潜水的乌贼著", sampleText: "")
        #expect(suffixZhu.title == "诡秘之主")
        #expect(suffixZhu.author == "爱潜水的乌贼")

        #expect(LocalTXTMetadataExtractor.extract(filenameTitle: "《剑来》全本精校版 2", sampleText: "").title == "剑来")

        // 噪音位于作者之后 / 无空格冒号。
        let noiseAfterAuthor = LocalTXTMetadataExtractor.extract(filenameTitle: "《尘缘》作者：烟雨江南（校对版全本）", sampleText: "")
        #expect(noiseAfterAuthor.title == "尘缘")
        #expect(noiseAfterAuthor.author == "烟雨江南")
        let byWithNoise = LocalTXTMetadataExtractor.extract(filenameTitle: "《庆余年》by 猫腻 精校版", sampleText: "")
        #expect(byWithNoise.title == "庆余年")
        #expect(byWithNoise.author == "猫腻")
        let compactColon = LocalTXTMetadataExtractor.extract(filenameTitle: "斗破苍穹作者：天蚕土豆", sampleText: "")
        #expect(compactColon.title == "斗破苍穹")
        #expect(compactColon.author == "天蚕土豆")
        let noiseBeforeAuthor = LocalTXTMetadataExtractor.extract(filenameTitle: "剑来 全本精校版 作者：烽火戏诸侯", sampleText: "")
        #expect(noiseBeforeAuthor.title == "剑来")
        #expect(noiseBeforeAuthor.author == "烽火戏诸侯")

        // 保守策略：不应误截正常书名中的数字、英文 by 或包含「著」「作者」的普通词。
        #expect(LocalTXTMetadataExtractor.extract(filenameTitle: "三体 2", sampleText: "").title == "三体 2")
        #expect(LocalTXTMetadataExtractor.extract(filenameTitle: "《三体》 2", sampleText: "").title == "《三体》 2")
        let englishBy = LocalTXTMetadataExtractor.extract(filenameTitle: "Stand by Me", sampleText: "")
        #expect(englishBy.title == "Stand by Me")
        #expect(englishBy.author == "")
        for unchanged in ["名著选读", "世界名著", "著作权法", "《小作者日记》", "世界 经典名著"] {
            let parsed = LocalTXTMetadataExtractor.extract(filenameTitle: unchanged, sampleText: "")
            #expect(parsed.author == "", "unexpected author for \(unchanged)")
        }
    }

    @Test func txtRebuildSpecUnifiesRestoreReplacementAndEncodingRules() {
        let base = LocalBook(
            id: String(repeating: "c", count: 64),
            title: "书",
            author: "",
            format: .txt,
            chapters: [],
            navigation: [],
            txtChapterPattern: "^第.+章$",
            txtChapterTitleReplacement: "$1",
            txtEncodingName: nil,
            coverPath: nil,
            importedAt: Date()
        )
        let patternChange = LocalBookLibraryWorker.txtRebuildSpec(
            current: base,
            restoredPattern: "^# .+$",
            restoredReplacement: nil,
            restoredEncodingName: nil
        )
        #expect(patternChange?.pattern == "^# .+$")
        #expect(patternChange?.replacement == "")
        #expect(patternChange?.allowUnmatchedFallback == false)

        let encodingOnly = LocalBookLibraryWorker.txtRebuildSpec(
            current: base,
            restoredPattern: nil,
            restoredReplacement: nil,
            restoredEncodingName: "GB18030"
        )
        #expect(encodingOnly?.pattern == "^第.+章$")
        #expect(encodingOnly?.replacement == "$1")
        #expect(encodingOnly?.encodingName == "GB18030")
        #expect(encodingOnly?.allowUnmatchedFallback == true)
    }

    @Test func searchMatchLocateReturnsExcerptAndUTF16Offset() throws {
        let text = "前情提要：那夜风很大。\n\n陈平安握紧了腰间的长剑，静静看着远方。"
        let hit = try #require(ReaderBookSearchMatch.locate(in: text, for: "长剑"))
        #expect(hit.excerpt.contains("长剑"))
        let expected = (text as NSString).range(of: "长剑").location
        #expect(hit.utf16Offset == expected)
    }
}
