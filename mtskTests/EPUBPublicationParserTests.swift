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
}
