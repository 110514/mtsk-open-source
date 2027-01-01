//
//  LocalPDFContentKindTests.swift
//  mtskTests
//
//  PDF「文字小说 / 扫描漫画」判定与阅读模式持久化。
//  结论只用于决定打开哪个阅读器，判定不出来时必须回落到正文阅读器，
//  所以这里重点验证保守行为：模糊样本一律 .unknown。
//

import PDFKit
import Testing
import UIKit
@testable import mtsk

@Suite("Local PDF content kind")
struct LocalPDFContentKindTests {
    // MARK: - 纯判定

    @Test func textPagesAreText() {
        let samples = (0..<12).map { _ in
            LocalPDFContentKindDetector.Sample(characters: 900, inkRatio: 0.12)
        }
        #expect(LocalPDFContentKindDetector.classify(samples) == .text)
    }

    @Test func fullBleedImagePagesAreComic() {
        let samples = (0..<12).map { _ in
            LocalPDFContentKindDetector.Sample(characters: 0, inkRatio: 0.58)
        }
        #expect(LocalPDFContentKindDetector.classify(samples) == .comic)
    }

    @Test func mixedSamplesStayUnknown() {
        let samples = (0..<12).map { index in
            index.isMultiple(of: 2)
                ? LocalPDFContentKindDetector.Sample(characters: 900, inkRatio: 0.10)
                : LocalPDFContentKindDetector.Sample(characters: 0, inkRatio: 0.58)
        }
        #expect(LocalPDFContentKindDetector.classify(samples) == .unknown)
    }

    /// 带 OCR 文字层的扫描漫画：字数够不上正文页，墨迹没到画页下限的一半以上，判不出来就不猜。
    @Test func ocrScannedPagesStayUnknown() {
        let samples = (0..<12).map { _ in
            LocalPDFContentKindDetector.Sample(characters: 120, inkRatio: 0.55)
        }
        #expect(LocalPDFContentKindDetector.classify(samples) == .unknown)
    }

    /// 文字页但整页铺满图片（比如含大图的排版稿）不当正文处理。
    @Test func denseTextPagesAreNotText() {
        let samples = (0..<12).map { _ in
            LocalPDFContentKindDetector.Sample(characters: 900, inkRatio: 0.62)
        }
        #expect(LocalPDFContentKindDetector.classify(samples) == .unknown)
    }

    @Test func tooFewSamplesStayUnknown() {
        #expect(LocalPDFContentKindDetector.classify([]) == .unknown)
        #expect(LocalPDFContentKindDetector.classify([
            LocalPDFContentKindDetector.Sample(characters: 900, inkRatio: 0.1)
        ]) == .unknown)
    }

    @Test func medianTakesLowerMiddle() {
        #expect(LocalPDFContentKindDetector.median([]) == 0)
        #expect(LocalPDFContentKindDetector.median([0.5]) == 0.5)
        #expect(LocalPDFContentKindDetector.median([0.9, 0.1, 0.5]) == 0.5)
    }

    // MARK: - 采样

    @Test func samplingCoversFirstAndLastPage() {
        let indices = LocalPDFContentKindDetector.sampleIndices(pageCount: 180)
        #expect(indices.count == LocalPDFContentKindDetector.sampleCount)
        #expect(indices.first == 0)
        #expect(indices.last == 179)
        #expect(indices == indices.sorted())
        #expect(Set(indices).count == indices.count)
    }

    @Test func shortDocumentsSampleEveryPage() {
        #expect(LocalPDFContentKindDetector.sampleIndices(pageCount: 3) == [0, 1, 2])
        #expect(LocalPDFContentKindDetector.sampleIndices(pageCount: 1) == [0])
        #expect(LocalPDFContentKindDetector.sampleIndices(pageCount: 0).isEmpty)
    }

    // MARK: - 阅读模式

    @Test func readingModeDefaultsToAuto() {
        let defaults = UserDefaults(suiteName: "LocalPDFContentKindTests.mode")!
        defaults.removePersistentDomain(forName: "LocalPDFContentKindTests.mode")
        defer { defaults.removePersistentDomain(forName: "LocalPDFContentKindTests.mode") }

        #expect(LocalBookReadingMode.stored(bookID: "book", defaults: defaults) == .auto)
        LocalBookReadingMode.store(.comic, bookID: "book", defaults: defaults)
        #expect(LocalBookReadingMode.stored(bookID: "book", defaults: defaults) == .comic)
        // 回到自动要删键，否则「自动」会被当成一次手动选择写进备份。
        LocalBookReadingMode.store(.auto, bookID: "book", defaults: defaults)
        #expect(defaults.string(forKey: "local.book.readingMode.book") == nil)
        #expect(LocalBookReadingMode.stored(bookID: "book", defaults: defaults) == .auto)
    }

    @Test func kindCacheRoundTrip() {
        let defaults = UserDefaults(suiteName: "LocalPDFContentKindTests.cache")!
        defaults.removePersistentDomain(forName: "LocalPDFContentKindTests.cache")
        defer { defaults.removePersistentDomain(forName: "LocalPDFContentKindTests.cache") }

        #expect(LocalPDFContentKindDetector.cachedKind(bookID: "book", defaults: defaults) == nil)
        LocalPDFContentKindDetector.store(.comic, bookID: "book", defaults: defaults)
        LocalPDFContentKindDetector.store(.text, bookID: "other", defaults: defaults)
        #expect(LocalPDFContentKindDetector.cachedKind(bookID: "book", defaults: defaults) == .comic)
        #expect(LocalPDFContentKindDetector.cachedKind(bookID: "other", defaults: defaults) == .text)
        LocalPDFContentKindDetector.clearCache(defaults: defaults)
        #expect(LocalPDFContentKindDetector.cachedKind(bookID: "book", defaults: defaults) == nil)
    }

    // MARK: - 文档级判定

    @Test @MainActor func generatedTextDocumentIsText() throws {
        let document = try makeDocument(pageCount: 4) { context, _ in
            drawText(String(repeating: "字", count: 500), in: context)
        }
        #expect(LocalPDFContentKindDetector.detect(document: document) == .text)
    }

    @Test @MainActor func generatedImageDocumentIsComic() throws {
        let document = try makeDocument(pageCount: 4) { context, _ in
            context.cgContext.setFillColor(UIColor.black.cgColor)
            context.cgContext.fill(context.pdfContextBounds)
        }
        #expect(LocalPDFContentKindDetector.detect(document: document) == .comic)
    }

    /// 目录式文档：文字页和空白页各半，判定不出来就交给正文阅读器。
    @Test @MainActor func generatedMixedDocumentIsUnknown() throws {
        let document = try makeDocument(pageCount: 4) { context, page in
            if page.isMultiple(of: 2) { drawText(String(repeating: "字", count: 500), in: context) }
        }
        #expect(LocalPDFContentKindDetector.detect(document: document) == .unknown)
    }

    // MARK: - 测试用 PDF

    private struct PDFFixtureError: Error {}

    @MainActor
    private func drawText(_ text: String, in context: UIGraphicsPDFRendererContext) {
        let attributes: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 12)]
        (text as NSString).draw(in: context.pdfContextBounds.insetBy(dx: 24, dy: 24),
                                withAttributes: attributes)
    }

    @MainActor
    private func makeDocument(
        pageCount: Int,
        draw: @escaping (UIGraphicsPDFRendererContext, Int) -> Void
    ) throws -> PDFDocument {
        let bounds = CGRect(x: 0, y: 0, width: 595, height: 842)
        let renderer = UIGraphicsPDFRenderer(bounds: bounds)
        let data = renderer.pdfData { context in
            for page in 0..<pageCount {
                context.beginPage()
                draw(context, page)
            }
        }
        guard let document = PDFDocument(data: data) else { throw PDFFixtureError() }
        return document
    }
}
