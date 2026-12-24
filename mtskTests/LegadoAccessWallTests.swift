import Foundation
import XCTest
@testable import mtsk

final class LegadoAccessWallTests: XCTestCase {
    func testShortLoginNoticeIsStillBlocked() {
        let notice = "该站点需要登录后才能访问，请先完成登录验证。"
        XCTAssertEqual(
            LegadoContentPostProcessor.accessWallKind(in: notice, readableContent: notice),
            .login
        )
    }

    func testLongChapterMentioningLoginAfterIsNotBlocked() {
        // 复现：完整章节正文里出现「下次登录后存活」被误判登录墙。
        let chapter = "增加自己下次登录后存活的概率。" + String(repeating: "正文内容继续展开。", count: 80)
        XCTAssertNil(
            LegadoContentPostProcessor.accessWallKind(in: chapter, readableContent: chapter)
        )
    }

    func testLongChapterMentioningPaidChapterIsNotBlocked() {
        let chapter = "作者的话：后面是付费章节。" + String(repeating: "正文内容继续展开。", count: 80)
        XCTAssertNil(
            LegadoContentPostProcessor.accessWallKind(in: chapter, readableContent: chapter)
        )
    }

    func testShortPaymentNoticeIsStillBlocked() {
        let notice = "这是付费章节，请购买本章后继续阅读。"
        XCTAssertEqual(
            LegadoContentPostProcessor.accessWallKind(in: notice, readableContent: notice),
            .payment
        )
    }

    func testImageDataDoesNotInflateReadableLength() {
        // 短墙面后面挂一张大图（评论卡 SVG data URI）不能靠数据长度绕过拦截。
        let notice = "请登录后阅读。<img src=\"data:image/svg+xml;base64,"
            + String(repeating: "QUJD", count: 500)
            + "\">"
        XCTAssertEqual(
            LegadoContentPostProcessor.accessWallKind(in: notice, readableContent: notice),
            .login
        )
    }

    func testThresholdBoundary() {
        let threshold = LegadoContentPostProcessor.accessWallLongContentThreshold
        let justBelow = "登录后" + String(repeating: "字", count: threshold - 4)
        let atThreshold = "登录后" + String(repeating: "字", count: threshold - 3)
        XCTAssertEqual(
            LegadoContentPostProcessor.accessWallKind(in: justBelow, readableContent: justBelow),
            .login
        )
        XCTAssertNil(
            LegadoContentPostProcessor.accessWallKind(in: atThreshold, readableContent: atThreshold)
        )
    }
}
