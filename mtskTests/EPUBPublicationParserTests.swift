import CryptoKit
import Foundation
import Testing
@testable import mtsk

@Suite("EPUB publication parser compatibility")
struct EPUBPublicationParserTests {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("epub-parser-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func writeFile(_ relativePath: String, data: Data, in root: URL) throws {
        let url = root.appendingPathComponent(relativePath)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url)
    }

    private func writeText(_ relativePath: String, _ text: String, in root: URL) throws {
        try writeFile(relativePath, data: Data(text.utf8), in: root)
    }

    private func writeStandardContainer(opfPath: String = "OEBPS/content.opf", in root: URL) throws {
        let container = """
        <?xml version="1.0" encoding="UTF-8"?>
        <container version="1.0" xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <rootfiles>
            <rootfile full-path="\(opfPath)" media-type="application/oebps-package+xml"/>
          </rootfiles>
        </container>
        """
        try writeText("META-INF/container.xml", container, in: root)
    }

    @Test func mimetypeToleratesMissingAndBOMAndRejectsWrongType() throws {
        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>无 MIME 测试书</dc:title>
          </metadata>
          <manifest>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="ch1"/>
          </spine>
        </package>
        """

        // 1. 缺失 mimetype 但结构完整 → 允许导入
        let missingDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: missingDir) }
        try writeStandardContainer(in: missingDir)
        try writeText("OEBPS/content.opf", opf, in: missingDir)
        try writeText("OEBPS/ch1.xhtml", "<html><body><p>正文</p></body></html>", in: missingDir)
        let missingResult = try EPUBPublicationParser.parse(at: missingDir, fallbackTitle: "回退名")
        #expect(missingResult.title == "无 MIME 测试书")
        #expect(missingResult.chapters.count == 1)

        // 2. mimetype 带 UTF-8 BOM → 允许导入
        var bomMime = Data([0xEF, 0xBB, 0xBF])
        bomMime.append(Data("application/epub+zip\r\n".utf8))
        try writeFile("mimetype", data: bomMime, in: missingDir)
        let bomResult = try EPUBPublicationParser.parse(at: missingDir, fallbackTitle: "回退名")
        #expect(bomResult.chapters.count == 1)

        // 3. mimetype 为非 EPUB 类型 → 拒绝
        try writeText("mimetype", "application/vnd.oasis.opendocument.text", in: missingDir)
        #expect(throws: (any Error).self) {
            _ = try EPUBPublicationParser.parse(at: missingDir, fallbackTitle: "回退名")
        }

        // 4. 既无 mimetype 也无 container.xml 和 .opf → 拒绝
        let emptyDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: emptyDir) }
        try writeText("notes.txt", "not an epub", in: emptyDir)
        #expect(throws: (any Error).self) {
            _ = try EPUBPublicationParser.parse(at: emptyDir, fallbackTitle: "回退名")
        }
    }

    @Test func xmlFallbackParsesGB18030AndBareAmpersandAndRejectsBrokenXML() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeStandardContainer(in: dir)

        let gbEncoding = String.Encoding(
            rawValue: CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        )
        let opfText = """
        <?xml version="1.0" encoding="GB18030"?>
        <package version="2.0" xmlns="http://www.idpf.org/2007/opf">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>风 & 雪</dc:title>
            <dc:description><![CDATA[风 & 云 <第一卷> 江湖篇]]></dc:description>
            <dc:creator>甲作者</dc:creator>
            <dc:creator>甲作者</dc:creator>
            <dc:creator>乙作者</dc:creator>
          </metadata>
          <manifest>
            <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine toc="ncx">
            <itemref idref="ch1"/>
          </spine>
        </package>
        """
        let ncxText = """
        <?xml version="1.0" encoding="GB18030"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
          <navMap>
            <navPoint id="p1" playOrder="1">
              <navLabel><text>序章 A & B</text></navLabel>
              <content src="ch1.xhtml"/>
            </navPoint>
          </navMap>
        </ncx>
        """
        try writeFile("OEBPS/content.opf", data: try #require(opfText.data(using: gbEncoding)), in: dir)
        try writeFile("OEBPS/toc.ncx", data: try #require(ncxText.data(using: gbEncoding)), in: dir)
        try writeText("OEBPS/ch1.xhtml", "<html><body><p>内容</p></body></html>", in: dir)

        let result = try EPUBPublicationParser.parse(at: dir, fallbackTitle: "回退")
        #expect(result.title == "风 & 雪")
        #expect(result.introduction == "风 & 云 <第一卷> 江湖篇")
        #expect(result.author == "甲作者、乙作者")
        #expect(result.navigation.map(\.title) == ["序章 A & B"])
        #expect(result.chapters.map(\.title) == ["序章 A & B"])

        // 完全损坏的 XML（未闭合标签）仍需抛错
        try writeText("OEBPS/content.opf", "<package><metadata><dc:title>broken", in: dir)
        #expect(throws: (any Error).self) {
            _ = try EPUBPublicationParser.parse(at: dir, fallbackTitle: "回退")
        }
    }

    @Test func spineSkipsDuplicatesMissingFilesAndImagesWhileRejectingEmptySpine() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeStandardContainer(in: dir)

        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>容错测试</dc:title>
          </metadata>
          <manifest>
            <item id="img" href="cover.jpg" media-type="image/jpeg"/>
            <item id="missing" href="missing.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
            <item id="ch2" href="ch2.xhtml" media-type="text/html"/>
          </manifest>
          <spine>
            <itemref idref="no-such-id"/>
            <itemref idref="img"/>
            <itemref idref="missing"/>
            <itemref idref="ch1"/>
            <itemref idref="ch1"/>
            <itemref idref="ch2"/>
          </spine>
        </package>
        """
        try writeText("OEBPS/content.opf", opf, in: dir)
        try writeFile("OEBPS/cover.jpg", data: Data([0xFF, 0xD8, 0xFF, 0xD9]), in: dir)
        try writeText("OEBPS/ch1.xhtml", "<html><body><p>一</p></body></html>", in: dir)
        try writeText("OEBPS/ch2.xhtml", "<html><body><p>二</p></body></html>", in: dir)

        let result = try EPUBPublicationParser.parse(at: dir, fallbackTitle: "回退")
        #expect(result.chapters.count == 2)

        let unreadableOPF = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
          <metadata/>
          <manifest>
            <item id="img" href="cover.jpg" media-type="image/jpeg"/>
          </manifest>
          <spine>
            <itemref idref="img"/>
          </spine>
        </package>
        """
        try writeText("OEBPS/content.opf", unreadableOPF, in: dir)
        #expect(throws: (any Error).self) {
            _ = try EPUBPublicationParser.parse(at: dir, fallbackTitle: "回退")
        }
    }

    @Test func pathResolutionHandlesBackslashPercentDoubleEncodingCaseAndBlocksTraversal() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeStandardContainer(in: dir)

        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>路径测试</dc:title>
          </metadata>
          <manifest>
            <item id="c1" href="Text\\ch%20one.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="Text/100% pure.xhtml" media-type="application/xhtml+xml"/>
            <item id="c3" href="Text/double%2520space.xhtml" media-type="application/xhtml+xml"/>
            <item id="c4" href="text/UpperCase.XHTML" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="c1"/>
            <itemref idref="c2"/>
            <itemref idref="c3"/>
            <itemref idref="c4"/>
          </spine>
        </package>
        """
        try writeText("OEBPS/content.opf", opf, in: dir)
        try writeText("OEBPS/Text/ch one.xhtml", "<html><body><p>1</p></body></html>", in: dir)
        try writeText("OEBPS/Text/100% pure.xhtml", "<html><body><p>2</p></body></html>", in: dir)
        try writeText("OEBPS/Text/double space.xhtml", "<html><body><p>3</p></body></html>", in: dir)
        try writeText("OEBPS/Text/uppercase.xhtml", "<html><body><p>4</p></body></html>", in: dir)

        let result = try EPUBPublicationParser.parse(at: dir, fallbackTitle: "回退")
        #expect(result.chapters.count == 4)

        // 目录穿越必须继续拒绝
        let traversalOPF = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
          <metadata/>
          <manifest>
            <item id="esc" href="../../outside.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="esc"/>
          </spine>
        </package>
        """
        try writeText("OEBPS/content.opf", traversalOPF, in: dir)
        #expect(throws: (any Error).self) {
            _ = try EPUBPublicationParser.parse(at: dir, fallbackTitle: "回退")
        }
    }

    @Test func fontDeobfuscationHandlesIDPFAdobeVariantsDuplicatesAndRejectsDRMOrNonFont() throws {
        // Helper to XOR prefix bytes
        func xorPrefix(_ data: Data, key: [UInt8], count: Int) -> Data {
            var out = data
            for i in 0..<min(count, out.count) { out[i] ^= key[i % key.count] }
            return out
        }

        // 1. IDPF SHA-1 + duplicate entry (must NOT double-XOR)
        let idpfDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: idpfDir) }
        try writeStandardContainer(in: idpfDir)
        let idpfID = "urn:example:book-1234"
        let idpfKey = Array(Insecure.SHA1.hash(data: Data(idpfID.utf8)))
        let plainFont = Data((0..<1200).map { UInt8(truncatingIfNeeded: $0 &* 17) })
        let idpfObf = xorPrefix(plainFont, key: idpfKey, count: 1040)
        try writeFile("OEBPS/Fonts/test.ttf", data: idpfObf, in: idpfDir)
        try writeText("OEBPS/ch1.xhtml", "<html><body><p>1</p></body></html>", in: idpfDir)
        try writeText("OEBPS/content.opf", """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="3.0" unique-identifier="uid" xmlns="http://www.idpf.org/2007/opf">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="uid">urn:example: book-1234</dc:identifier>
          </metadata>
          <manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>
          <spine><itemref idref="c1"/></spine>
        </package>
        """, in: idpfDir)
        try writeText("META-INF/encryption.xml", """
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                    xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/Fonts/test.ttf"/></enc:CipherData>
          </enc:EncryptedData>
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/Fonts/test.ttf"/></enc:CipherData>
          </enc:EncryptedData>
        </encryption>
        """, in: idpfDir)
        _ = try EPUBPublicationParser.parse(at: idpfDir, fallbackTitle: "IDPF")
        let restoredIDPF = try Data(contentsOf: idpfDir.appendingPathComponent("OEBPS/Fonts/test.ttf"))
        #expect(restoredIDPF == plainFont)

        // 2. Adobe 32-char hex UUID fallback (uppercase URN:UUID: without hyphens in secondary identifier)
        let adobeDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: adobeDir) }
        try writeStandardContainer(in: adobeDir)
        let uuid = try #require(UUID(uuidString: "550e8400-e29b-41d4-a716-446655440000"))
        var rawUUID = uuid.uuid
        let adobeKey = withUnsafeBytes(of: &rawUUID) { Array($0) }
        let adobeObf = xorPrefix(plainFont, key: adobeKey, count: 1024)
        try writeFile("OEBPS/Fonts/adobe.otf", data: adobeObf, in: adobeDir)
        try writeText("OEBPS/ch1.xhtml", "<html><body><p>1</p></body></html>", in: adobeDir)
        try writeText("OEBPS/content.opf", """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="2.0" unique-identifier="isbn" xmlns="http://www.idpf.org/2007/opf">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:opf="http://www.idpf.org/2007/opf">
            <dc:identifier id="isbn">978-0-123456-78-9</dc:identifier>
            <dc:identifier opf:scheme="UUID">URN:UUID:550e8400e29b41d4a716446655440000</dc:identifier>
          </metadata>
          <manifest><item id="c1" href="ch1.xhtml" media-type="application/xhtml+xml"/></manifest>
          <spine><itemref idref="c1"/></spine>
        </package>
        """, in: adobeDir)
        try writeText("META-INF/encryption.xml", """
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container"
                    xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://ns.adobe.com/pdf/enc#RC"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/Fonts/adobe.otf"/></enc:CipherData>
          </enc:EncryptedData>
        </encryption>
        """, in: adobeDir)
        _ = try EPUBPublicationParser.parse(at: adobeDir, fallbackTitle: "Adobe")
        let restoredAdobe = try Data(contentsOf: adobeDir.appendingPathComponent("OEBPS/Fonts/adobe.otf"))
        #expect(restoredAdobe == plainFont)

        // 3. 未知 DRM 算法必须拒绝
        try writeText("META-INF/encryption.xml", """
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.w3.org/2001/04/xmlenc#aes128-cbc"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/ch1.xhtml"/></enc:CipherData>
          </enc:EncryptedData>
        </encryption>
        """, in: adobeDir)
        #expect(throws: (any Error).self) {
            _ = try EPUBPublicationParser.parse(at: adobeDir, fallbackTitle: "DRM")
        }

        // 4. 将非字体资源标记为混淆字体必须拒绝
        try writeText("META-INF/encryption.xml", """
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns:enc="http://www.w3.org/2001/04/xmlenc#">
          <enc:EncryptedData>
            <enc:EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
            <enc:CipherData><enc:CipherReference URI="OEBPS/ch1.xhtml"/></enc:CipherData>
          </enc:EncryptedData>
        </encryption>
        """, in: adobeDir)
        #expect(throws: (any Error).self) {
            _ = try EPUBPublicationParser.parse(at: adobeDir, fallbackTitle: "NonFont")
        }
    }

    @Test func navAndNCXFallbackAndMetadataAndCoverWork() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeStandardContainer(in: dir)

        let opf = """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>元信息测试</dc:title>
            <dc:creator>烟雨江南</dc:creator>
            <dc:description>&lt;p&gt;第一段简介。&lt;/p&gt;&lt;p&gt;第二段简介。&lt;/p&gt;</dc:description>
            <dc:subject>Science Fiction</dc:subject>
            <dc:subject>科幻、悬疑</dc:subject>
            <meta name="cover" content="Images/cover.jpg"/>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine toc="ncx">
            <itemref idref="ch1"/>
          </spine>
        </package>
        """
        try writeText("OEBPS/content.opf", opf, in: dir)
        try writeFile("OEBPS/Images/cover.jpg", data: Data([0xFF, 0xD8, 0xFF, 0xD9]), in: dir)
        try writeText("OEBPS/ch1.xhtml", "<html><body><p>正文</p></body></html>", in: dir)

        // EPUB3 Nav 含命名空间属性 `epub:type="toc"`
        try writeText("OEBPS/nav.xhtml", """
        <html xmlns="http://www.w3.org/1999/xhtml" xmlns:epub="http://www.idpf.org/2007/ops">
          <body>
            <nav epub:type="landmarks"><ol><li><a href="ch1.xhtml">地标</a></li></ol></nav>
            <nav epub:type="toc"><ol><li><a href="ch1.xhtml">第一章 启程</a></li></ol></nav>
          </body>
        </html>
        """, in: dir)
        let navResult = try EPUBPublicationParser.parse(at: dir, fallbackTitle: "回退")
        #expect(navResult.navigation.map(\.title) == ["第一章 启程"])
        #expect(navResult.cover == "OEBPS/Images/cover.jpg")
        #expect(navResult.introduction == "第一段简介。\n第二段简介。")
        #expect(navResult.tags == ["Science Fiction", "科幻", "悬疑"])

        // Nav 为空时回退到 NCX，同时测试 `<guide type="cover">` 封面页提取
        try writeText("OEBPS/nav.xhtml", "<html><body><nav epub:type=\"toc\"></nav></body></html>", in: dir)
        try writeText("OEBPS/toc.ncx", """
        <?xml version="1.0" encoding="UTF-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
          <navMap>
            <navPoint id="n1" playOrder="1">
              <navLabel><text>NCX 第一章</text></navLabel>
              <content src="ch1.xhtml"/>
            </navPoint>
          </navMap>
        </ncx>
        """, in: dir)
        try writeText("OEBPS/cover.xhtml", "<html><body><img src=\"Images/cover.jpg\"/></body></html>", in: dir)
        try writeText("OEBPS/content.opf", """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="2.0" xmlns="http://www.idpf.org/2007/opf">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>指南封面</dc:title>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="ch1" href="ch1.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine toc="ncx">
            <itemref idref="ch1"/>
          </spine>
          <guide>
            <reference type="cover" href="cover.xhtml"/>
          </guide>
        </package>
        """, in: dir)
        let ncxResult = try EPUBPublicationParser.parse(at: dir, fallbackTitle: "回退")
        #expect(ncxResult.navigation.map(\.title) == ["NCX 第一章"])
        #expect(ncxResult.cover == "OEBPS/Images/cover.jpg")
    }

    @Test func spineLayoutDetectsFixedPagesWithCaseMismatch() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeStandardContainer(in: dir)
        try writeText("OEBPS/content.opf", """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
          <metadata>
            <meta property="rendition:layout">pre-paginated</meta>
          </metadata>
          <manifest>
            <item id="p1" href="Text/Page1.XHTML" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="p1"/>
          </spine>
        </package>
        """, in: dir)
        try writeText("OEBPS/Text/page1.xhtml", "<html><body><p>P1</p></body></html>", in: dir)
        let layout = try EPUBPublicationParser.spineLayout(in: dir)
        #expect(layout.isEntirelyFixed)
        #expect(layout.containsFixedPage)
    }

    @Test func nestedNavAndNCXPreserveVolumeHierarchy() throws {
        // 1. EPUB 3 nested <nav epub:type="toc">
        let navDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: navDir) }
        try writeStandardContainer(in: navDir)
        try writeText("OEBPS/content.opf", """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="3.0" xmlns="http://www.idpf.org/2007/opf">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>分卷 EPUB3</dc:title>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>
            <item id="v2" href="v2.xhtml" media-type="application/xhtml+xml"/>
            <item id="c3" href="c3.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine>
            <itemref idref="c1"/>
            <itemref idref="c2"/>
            <itemref idref="v2"/>
            <itemref idref="c3"/>
          </spine>
        </package>
        """, in: navDir)
        try writeText("OEBPS/nav.xhtml", """
        <html xmlns:epub="http://www.idpf.org/2007/ops"><body>
          <nav epub:type="toc">
            <ol>
              <li>
                <a href="c1.xhtml">第一卷 起源</a>
                <ol>
                  <li><a href="c1.xhtml">第一章 初遇</a></li>
                  <li><a href="c2.xhtml">第二章 启程</a></li>
                </ol>
              </li>
              <li>
                <a href="v2.xhtml">第二卷 破局</a>
                <ol>
                  <li><a href="c3.xhtml">第三章 暗流</a></li>
                </ol>
              </li>
            </ol>
          </nav>
        </body></html>
        """, in: navDir)
        for name in ["c1.xhtml", "c2.xhtml", "v2.xhtml", "c3.xhtml"] {
            try writeText("OEBPS/\(name)", "<html><body><p>正文</p></body></html>", in: navDir)
        }
        let navResult = try EPUBPublicationParser.parse(at: navDir, fallbackTitle: "回退")
        #expect(navResult.navigation.map(\.title) == ["第一章 初遇", "第二章 启程", "第二卷 破局", "第三章 暗流"])
        #expect(navResult.navigation.map(\.volumeTitle) == ["第一卷 起源", "第一卷 起源", "第二卷 破局", "第二卷 破局"])

        // 2. EPUB 2 nested toc.ncx
        let ncxDir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: ncxDir) }
        try writeStandardContainer(in: ncxDir)
        try writeText("OEBPS/content.opf", """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="2.0" xmlns="http://www.idpf.org/2007/opf">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:title>分卷 EPUB2</dc:title>
          </metadata>
          <manifest>
            <item id="ncx" href="toc.ncx" media-type="application/x-dtbncx+xml"/>
            <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>
            <item id="c3" href="c3.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine toc="ncx">
            <itemref idref="c1"/>
            <itemref idref="c2"/>
            <itemref idref="c3"/>
          </spine>
        </package>
        """, in: ncxDir)
        try writeText("OEBPS/toc.ncx", """
        <?xml version="1.0" encoding="UTF-8"?>
        <ncx xmlns="http://www.daisy.org/z3986/2005/ncx/" version="2005-1">
          <navMap>
            <navPoint id="v1" playOrder="1">
              <navLabel><text>第一卷 江南</text></navLabel>
              <content src="c1.xhtml"/>
              <navPoint id="c1" playOrder="2">
                <navLabel><text>第一章 风起</text></navLabel>
                <content src="c1.xhtml"/>
              </navPoint>
              <navPoint id="c2" playOrder="3">
                <navLabel><text>第二章 听雨</text></navLabel>
                <content src="c2.xhtml"/>
              </navPoint>
            </navPoint>
            <navPoint id="v2" playOrder="4">
              <navLabel><text>第二卷 塞北</text></navLabel>
              <content src="c3.xhtml"/>
              <navPoint id="c3" playOrder="5">
                <navLabel><text>第三章 踏雪</text></navLabel>
                <content src="c3.xhtml"/>
              </navPoint>
            </navPoint>
          </navMap>
        </ncx>
        """, in: ncxDir)
        for name in ["c1.xhtml", "c2.xhtml", "c3.xhtml"] {
            try writeText("OEBPS/\(name)", "<html><body><p>正文</p></body></html>", in: ncxDir)
        }
        let ncxResult = try EPUBPublicationParser.parse(at: ncxDir, fallbackTitle: "回退")
        #expect(ncxResult.navigation.map(\.title) == ["第一章 风起", "第二章 听雨", "第三章 踏雪"])
        #expect(ncxResult.navigation.map(\.volumeTitle) == ["第一卷 江南", "第一卷 江南", "第二卷 塞北"])
    }

    @Test func parseNavigationIsReadOnlyAndDoesNotRewriteObfuscatedFonts() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeStandardContainer(in: dir)
        try writeText("META-INF/encryption.xml", """
        <?xml version="1.0" encoding="UTF-8"?>
        <encryption xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
          <EncryptedData>
            <EncryptionMethod Algorithm="http://www.idpf.org/2008/embedding"/>
            <CipherData><CipherReference URI="OEBPS/font.otf"/></CipherData>
          </EncryptedData>
        </encryption>
        """, in: dir)
        try writeText("OEBPS/content.opf", """
        <?xml version="1.0" encoding="UTF-8"?>
        <package version="3.0" xmlns="http://www.idpf.org/2007/opf" unique-identifier="uid">
          <metadata xmlns:dc="http://purl.org/dc/elements/1.1/">
            <dc:identifier id="uid">urn:uuid:12345678-1234-1234-1234-1234567890ab</dc:identifier>
            <dc:title>只读导航测试</dc:title>
          </metadata>
          <manifest>
            <item id="nav" href="nav.xhtml" media-type="application/xhtml+xml" properties="nav"/>
            <item id="c1" href="c1.xhtml" media-type="application/xhtml+xml"/>
            <item id="c2" href="c2.xhtml" media-type="application/xhtml+xml"/>
          </manifest>
          <spine><itemref idref="c1"/><itemref idref="c2"/></spine>
        </package>
        """, in: dir)
        let originalFontBytes = Data(repeating: 0xAA, count: 64)
        try originalFontBytes.write(to: dir.appendingPathComponent("OEBPS/font.otf"))
        try writeText("OEBPS/nav.xhtml", """
        <html xmlns:epub="http://www.idpf.org/2007/ops"><body>
          <nav epub:type="toc"><ol>
            <li><span>第一卷</span><ol>
              <li><a href="c1.xhtml">第一章</a></li>
              <li><a href="c2.xhtml">第二章</a></li>
            </ol></li>
          </ol></nav>
        </body></html>
        """, in: dir)
        try writeText("OEBPS/c1.xhtml", "<html><body><p>A</p></body></html>", in: dir)
        try writeText("OEBPS/c2.xhtml", "<html><body><p>B</p></body></html>", in: dir)

        let navResult = try EPUBPublicationParser.parseNavigation(at: dir)
        let afterBytes = try Data(contentsOf: dir.appendingPathComponent("OEBPS/font.otf"))
        #expect(afterBytes == originalFontBytes)
        #expect(navResult.navigation.map(\.volumeTitle) == ["第一卷", "第一卷"])

        // Non-standard flat <nav> without direct <ol>/<ul> still falls back to direct <a> links.
        try writeText("OEBPS/nav.xhtml", """
        <html xmlns:epub="http://www.idpf.org/2007/ops"><body>
          <nav epub:type="toc">
            <a href="c1.xhtml">第一章</a>
            <a href="c2.xhtml">第二章</a>
          </nav>
        </body></html>
        """, in: dir)
        let flatResult = try EPUBPublicationParser.parseNavigation(at: dir)
        #expect(flatResult.navigation.map(\.path) == ["OEBPS/c1.xhtml", "OEBPS/c2.xhtml"])
        #expect(flatResult.navigation.map(\.title) == ["第一章", "第二章"])
    }

    @Test func flatNavIsEnrichedFromHierarchicalNCXOnlyWhenPathsAndOrderMatch() throws {
        // 1. Compatible order + #fragment preserved
        let flatNav = [
            LocalBook.Chapter(path: "OEBPS/c1.xhtml#toc_1", title: "第一章"),
            LocalBook.Chapter(path: "OEBPS/c1.xhtml#toc_2", title: "第二章"),
            LocalBook.Chapter(path: "OEBPS/c2.xhtml", title: "第三章")
        ]
        let nestedNCX = [
            LocalBook.Chapter(path: "OEBPS/c1.xhtml#toc_1", title: "第一章", volumeTitle: "第一卷 起源"),
            LocalBook.Chapter(path: "OEBPS/c1.xhtml#toc_2", title: "第二章", volumeTitle: "第一卷 起源"),
            LocalBook.Chapter(path: "OEBPS/c2.xhtml", title: "第三章", volumeTitle: "第二卷 破局")
        ]
        let merged = EPUBPublicationParser.enrichFlatNavigation(flatNav, withHierarchical: nestedNCX)
        #expect(merged.map(\.volumeTitle) == ["第一卷 起源", "第一卷 起源", "第二卷 破局"])
        #expect(merged.map(\.path) == flatNav.map(\.path))

        // 2. Inverted order must abort enrichment and keep original flat NAV
        let invertedNCX = [nestedNCX[2], nestedNCX[1], nestedNCX[0]]
        let unchanged = EPUBPublicationParser.enrichFlatNavigation(flatNav, withHierarchical: invertedNCX)
        #expect(unchanged == flatNav)
        #expect(unchanged.allSatisfy { $0.volumeTitle == nil })
    }

    @Test func flatEPUBVolumeGroupingHandlesPrefaceAndSixVolumesWhileGuardingFalsePositives() {
        var entries: [LocalBook.Chapter] = (1...57).map {
            LocalBook.Chapter(path: "pre_\($0).xhtml", title: "第\($0)章")
        }
        for vol in 1...6 {
            entries.append(LocalBook.Chapter(path: "vol_\(vol).xhtml", title: "第\(vol)卷"))
            entries.append(LocalBook.Chapter(path: "v\(vol)_c1.xhtml", title: "第\(57 + (vol - 1) * 2 + 1)章"))
            entries.append(LocalBook.Chapter(path: "v\(vol)_c2.xhtml", title: "第\(57 + (vol - 1) * 2 + 2)章"))
        }
        let grouped = EPUBPublicationParser.applyFlatVolumeGrouping(to: entries)
        #expect(grouped.count == entries.count)
        #expect(grouped.prefix(57).allSatisfy { $0.volumeTitle == nil })
        #expect(grouped[57].path == "vol_1.xhtml")
        #expect(grouped[57].volumeTitle == "第1卷")
        #expect(grouped[58].volumeTitle == "第1卷")
        #expect(grouped[59].volumeTitle == "第1卷")
        #expect(grouped[60].volumeTitle == "第2卷")
        #expect(Set(grouped.compactMap(\.volumeTitle)).count == 6)

        // Tankobon list without chapter children must stay ungrouped
        let tankobon = [
            LocalBook.Chapter(path: "v1.xhtml", title: "第一卷"),
            LocalBook.Chapter(path: "v2.xhtml", title: "第二卷"),
            LocalBook.Chapter(path: "v3.xhtml", title: "第三卷")
        ]
        #expect(EPUBPublicationParser.applyFlatVolumeGrouping(to: tankobon).allSatisfy { $0.volumeTitle == nil })

        // Modified noun phrases like "第一卷的秘密" must not trigger flat volume grouping
        let nounPhrases = [
            LocalBook.Chapter(path: "c1.xhtml", title: "第一卷的秘密"),
            LocalBook.Chapter(path: "c2.xhtml", title: "普通章节二"),
            LocalBook.Chapter(path: "c3.xhtml", title: "普通章节三")
        ]
        #expect(EPUBPublicationParser.applyFlatVolumeGrouping(to: nounPhrases).allSatisfy { $0.volumeTitle == nil })
        #expect(!CatalogVolumeTitleParser.isFlatEPUBVolumePageTitle("第一卷的秘密"))
    }

    @Test func epubCatalogValidationPreservesReadableTargetsAndBridgesOnlyWithinVolume() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        try writeText("c1.xhtml", "<p id=\"a\">1a</p><p id=\"b\">1b</p>", in: dir)
        try writeText("c2.xhtml", "<p>2</p>", in: dir)
        try writeText("bonus.xhtml", "<p>bonus</p>", in: dir)

        let existing = LocalBook(
            id: String(repeating: "e", count: 64),
            title: "T",
            author: "",
            format: .epub,
            chapters: [
                .init(path: "c1.xhtml", title: "C1"),
                .init(path: "extra.xhtml", title: "Extra"),
                .init(path: "c2.xhtml", title: "C2")
            ],
            navigation: [
                .init(path: "c1.xhtml", title: "C1", volumeTitle: "第一卷"),
                .init(path: "c2.xhtml", title: "C2", volumeTitle: "第一卷")
            ],
            coverPath: nil,
            importedAt: Date()
        )
        #expect(existing.catalogEntries.map(\.volumeTitle) == ["第一卷", "第一卷", "第一卷"])

        // Spine fallback preserves c2.xhtml even when omitted from navigation, so validation succeeds.
        try LocalBookLibraryWorker.validateEPUBCatalogCandidate(
            existing: existing,
            candidateNavigation: [.init(path: "c1.xhtml", title: "C1")],
            contentsURL: dir
        )

        // Dropping a non-spine readable document must throw.
        var existingWithBonus = existing
        existingWithBonus.navigation.append(.init(path: "bonus.xhtml", title: "Bonus", volumeTitle: "第一卷"))
        #expect(throws: (any Error).self) {
            try LocalBookLibraryWorker.validateEPUBCatalogCandidate(
                existing: existingWithBonus,
                candidateNavigation: [.init(path: "c1.xhtml", title: "C1")],
                contentsURL: dir
            )
        }

        // Dropping one of two distinct readable #fragment anchors in the same document must throw.
        var existingWithAnchors = existing
        existingWithAnchors.navigation = [
            .init(path: "c1.xhtml#a", title: "A", volumeTitle: "第一卷"),
            .init(path: "c1.xhtml#b", title: "B", volumeTitle: "第一卷")
        ]
        #expect(throws: (any Error).self) {
            try LocalBookLibraryWorker.validateEPUBCatalogCandidate(
                existing: existingWithAnchors,
                candidateNavigation: [.init(path: "c1.xhtml#a", title: "A")],
                contentsURL: dir
            )
        }
        #expect(throws: (any Error).self) {
            try LocalBookLibraryWorker.validateEPUBCatalogCandidate(
                existing: existingWithAnchors,
                candidateNavigation: [.init(path: "c1.xhtml", title: "C1")],
                contentsURL: dir
            )
        }
        // Preserving both anchors (even with updated volume metadata) succeeds.
        try LocalBookLibraryWorker.validateEPUBCatalogCandidate(
            existing: existingWithAnchors,
            candidateNavigation: [
                .init(path: "c1.xhtml#a", title: "A", volumeTitle: "卷一"),
                .init(path: "c1.xhtml#b", title: "B", volumeTitle: "卷一")
            ],
            contentsURL: dir
        )

        // Empty candidate when old navigation was non-empty must throw.
        #expect(throws: (any Error).self) {
            try LocalBookLibraryWorker.validateEPUBCatalogCandidate(
                existing: existing,
                candidateNavigation: [],
                contentsURL: dir
            )
        }

        // Unlisted page between different volumes stays unbridged (no cross-boundary leak).
        var split = existing
        split.navigation = [
            .init(path: "c1.xhtml", title: "C1", volumeTitle: "第一卷"),
            .init(path: "c2.xhtml", title: "C2", volumeTitle: "第二卷")
        ]
        #expect(split.catalogEntries.map(\.volumeTitle) == ["第一卷", nil, "第二卷"])
    }
}
