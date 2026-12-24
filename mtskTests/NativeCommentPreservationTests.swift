import Foundation
import XCTest
@testable import mtsk

final class NativeCommentPreservationTests: XCTestCase {
    func testNativeCommentTagIsPreservedForAnySource() {
        let html = "正文段落<comment count=\"12\" onPress=\"showComments(1)\"></comment>下一段"
        let result = ReaderInlineMedia.preservingNativeComments(in: html, includeInteractiveImages: false)
        XCTAssertFalse(result.contains("<comment"))
        XCTAssertTrue(result.contains("MTSKSourceComment:12"))
        XCTAssertTrue(result.contains("showComments(1)"))
    }

    func testPlainChapterHTMLIsUntouched() {
        let html = "正文段落<img src=\"https://example.com/a.jpg\">下一段"
        XCTAssertEqual(
            ReaderInlineMedia.preservingNativeComments(in: html, includeInteractiveImages: false),
            html
        )
    }

    func testCommentWithoutCountOrActionIsLeftAlone() {
        let html = "正文<comment>普通标签</comment>"
        XCTAssertEqual(
            ReaderInlineMedia.preservingNativeComments(in: html, includeInteractiveImages: false),
            html
        )
    }

    func testInteractiveImageConversionStaysOptIn() {
        let html = "<img src=\"https://example.com/a.jpg\" onPress=\"showComments(1)\">"
        XCTAssertEqual(
            ReaderInlineMedia.preservingNativeComments(in: html, includeInteractiveImages: false),
            html
        )
        XCTAssertNotEqual(
            ReaderInlineMedia.preservingNativeComments(in: html, includeInteractiveImages: true),
            html
        )
    }
}
