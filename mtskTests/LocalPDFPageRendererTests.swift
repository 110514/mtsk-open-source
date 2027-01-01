import Foundation
import PDFKit
import Testing
import UIKit
@testable import mtsk

@Suite("PDF comic page rendering")
struct LocalPDFPageRendererTests {
    @Test func viewportFitsBothAxesAndRespectsPixelBudget() throws {
        let phone = try #require(LocalPDFPageRenderer.Viewport(size: CGSize(width: 400, height: 800), scale: 3))
        #expect(phone.output(for: CGSize(width: 300, height: 400)) == CGSize(width: 1200, height: 1600))
        #expect(phone.output(for: CGSize(width: 700, height: 350)) == CGSize(width: 1200, height: 600))
        #expect(phone.output(for: .zero) == nil)

        let tablet = try #require(LocalPDFPageRenderer.Viewport(size: CGSize(width: 4096, height: 4096), scale: 2))
        #expect(tablet.output(for: CGSize(width: 100, height: 100)) == CGSize(width: 2048, height: 2048))
        #expect(tablet.output(for: CGSize(width: 1, height: 100)) == CGSize(width: 40, height: 4096))
    }

    @Test @MainActor func rotatedFilePagesUseSeparateRenderSettingsAndOriginalPageNumbers() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let url = directory.appendingPathComponent("original.pdf")
        let bounds = CGRect(x: 0, y: 0, width: 300, height: 400)
        let bytes = UIGraphicsPDFRenderer(bounds: bounds).pdfData { context in
            context.beginPage()
            context.beginPage()
            let drawing = context.cgContext
            drawing.setFillColor(red: 0, green: 0, blue: 0, alpha: 1)
            drawing.fill(CGRect(x: 55, y: 140, width: 190, height: 120))
        }
        let document = try #require(PDFDocument(data: bytes))
        let second = try #require(document.page(at: 1))
        second.rotation = 90
        let outline = PDFOutline()
        let entry = PDFOutline()
        entry.label = "正文"
        entry.destination = PDFDestination(page: second, at: .zero)
        outline.insertChild(entry, at: 0)
        document.outlineRoot = outline
        try #require(document.write(to: url))

        let renderer = LocalPDFPageRenderer(url: url)
        let count = try await renderer.pageCount()
        #expect(count == 2)
        let catalog = try await renderer.catalog(bookID: "fixture")
        #expect(catalog.map(\.url) == ["pdf-page-0", "pdf-page-1"])
        #expect(catalog.last?.title == "正文")

        let viewport = try #require(LocalPDFPageRenderer.Viewport(size: CGSize(width: 600, height: 600), scale: 1))
        let original = try await renderer.image(at: 1, viewport: viewport, trimMargins: false)
        #expect(!original.reused)
        #expect(original.image.size == CGSize(width: 600, height: 450))
        let trimmed = try await renderer.image(at: 1, viewport: viewport, trimMargins: true)
        #expect(!trimmed.reused)
        #expect(trimmed.image.size.height > trimmed.image.size.width)
        let warm = try await renderer.image(at: 1, viewport: viewport, trimMargins: false)
        #expect(warm.reused)
        let first = try await renderer.image(at: 0, viewport: viewport, trimMargins: false)
        #expect(first.image.size == CGSize(width: 450, height: 600))
        await renderer.clearCachedPages()
        let cleared = try await renderer.image(at: 1, viewport: viewport, trimMargins: false)
        #expect(!cleared.reused)
    }
}
