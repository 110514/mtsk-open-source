//
//  ReaderChromePolicyTests.swift
//  mtskTests
//
//  统一阅读器 chrome 策略：漫画侧滑返回方式与菜单 / 面板状态的组合。
//

import XCTest
@testable import mtsk

final class ReaderChromePolicyTests: XCTestCase {
    func testComicBackGestureFollowsModeAndChromeVisibility() {
        XCTAssertFalse(ReaderChromePolicy.allowsComicBackGesture(
            mode: .disabled, isChromeVisible: true, isBlockedByPanel: false, isExiting: false
        ))
        XCTAssertFalse(ReaderChromePolicy.allowsComicBackGesture(
            mode: .guarded, isChromeVisible: false, isBlockedByPanel: false, isExiting: false
        ))
        XCTAssertTrue(ReaderChromePolicy.allowsComicBackGesture(
            mode: .guarded, isChromeVisible: true, isBlockedByPanel: false, isExiting: false
        ))
        XCTAssertTrue(ReaderChromePolicy.allowsComicBackGesture(
            mode: .always, isChromeVisible: false, isBlockedByPanel: false, isExiting: false
        ))
        // 面板打开或正在退出期间一律不允许。
        XCTAssertFalse(ReaderChromePolicy.allowsComicBackGesture(
            mode: .always, isChromeVisible: true, isBlockedByPanel: true, isExiting: false
        ))
        XCTAssertFalse(ReaderChromePolicy.allowsComicBackGesture(
            mode: .guarded, isChromeVisible: true, isBlockedByPanel: false, isExiting: true
        ))
    }
}
