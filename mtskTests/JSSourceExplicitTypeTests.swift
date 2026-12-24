//
//  JSSourceExplicitTypeTests.swift
//  mtskTests
//
//  JS 书源搜索 / 发现结果里显式声明 type（含回到书源默认类型）的识别与缓存清理回归。
//

import Foundation
import XCTest
@testable import mtsk

final class JSSourceExplicitTypeTests: XCTestCase {
    private func makeSource(bookSourceType: Int? = nil) throws -> LegadoBookSource {
        var object: [String: Any] = [
            "bookSourceUrl": "https://example.com",
            "bookSourceName": "测试源"
        ]
        if let bookSourceType { object["bookSourceType"] = bookSourceType }
        return try LegadoSourceAdapter.decodeLegadoSource(from: object)
    }

    func testSearchBooksKeepsExplicitTypeDeclarationsDistinctFromOmittedType() throws {
        let source = try makeSource()
        let json = """
        [
          {"name": "声明漫画", "bookUrl": "https://example.com/comic", "type": 64},
          {"name": "显式声明文字", "bookUrl": "https://example.com/text", "type": 8},
          {"name": "省略类型", "bookUrl": "https://example.com/omitted"},
          {"name": "非法类型", "bookUrl": "https://example.com/invalid", "type": 0}
        ]
        """
        let parsed = try JSSourceMarshaller.parseSearchBooks(json, source: source, sourceID: "src")
        XCTAssertEqual(parsed.items.map(\.sourceType), ["comic", "text", "text", "text"])
        XCTAssertEqual(parsed.declaredTypes, [
            .init(detailURL: "https://example.com/comic", sourceType: "comic"),
            .init(detailURL: "https://example.com/text", sourceType: "text")
        ])
    }

    @MainActor
    func testExplicitDefaultDeclarationClearsStaleKindsWithoutTouchingManualOrConfirmed() throws {
        let suiteName = "js-explicit-type-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let overrideStore = BookReadingModeOverrideStore(defaults: defaults)
        let confirmedStore = ConfirmedBookContentKindStore(defaults: defaults)
        let store = BookRuntimeKindStore(
            defaults: defaults,
            overrideStore: overrideStore,
            confirmedStore: confirmedStore
        )
        let sourceID = "text-default"
        let url = "https://example.com/book/1"

        // 旧脚本声明是漫画。
        store.record(sourceType: "comic", sourceID: sourceID, urls: [url], sourceDefaultType: "text")
        XCTAssertEqual(store.sourceType(sourceID: sourceID, urls: [url]), "comic")

        // 脚本显式把书声明回书源默认文字：旧漫画声明应清除，解析回落到书源默认文字。
        store.record(sourceType: "text", sourceID: sourceID, urls: [url], sourceDefaultType: "text")
        XCTAssertNil(store.scriptDeclaredSourceType(sourceID: sourceID, urls: [url]))
        XCTAssertEqual(
            store.resolvedSourceType(sourceID: sourceID, urls: [url], fallbackSourceType: "text"),
            "text"
        )

        // 手动覆盖与正文确认缓存不被清理，且仍保持更高优先级。
        overrideStore.set(.audio, sourceID: sourceID)
        XCTAssertEqual(store.sourceType(sourceID: sourceID, urls: [url]), "audio")
        overrideStore.set(.auto, sourceID: sourceID)
        confirmedStore.record(.comic, sourceID: sourceID, bookID: url)
        XCTAssertEqual(store.sourceType(sourceID: sourceID, urls: [url]), "comic")

        // 默认漫画的源：显式声明回漫画同样更新掉旧文字声明。
        let comicSource = "comic-default"
        let comicURL = "https://example.com/book/2"
        store.record(sourceType: "text", sourceID: comicSource, urls: [comicURL], sourceDefaultType: "comic")
        XCTAssertEqual(store.scriptDeclaredSourceType(sourceID: comicSource, urls: [comicURL]), "text")
        store.record(sourceType: "comic", sourceID: comicSource, urls: [comicURL], sourceDefaultType: "comic")
        XCTAssertNil(store.scriptDeclaredSourceType(sourceID: comicSource, urls: [comicURL]))
        XCTAssertEqual(
            store.resolvedSourceType(sourceID: comicSource, urls: [comicURL], fallbackSourceType: "comic"),
            "comic"
        )
    }

    @MainActor
    func testExplicitDefaultDeclarationClearsAliasedDetailAndCatalogAddresses() throws {
        let suiteName = "js-explicit-type-alias-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let overrideStore = BookReadingModeOverrideStore(defaults: defaults)
        let confirmedStore = ConfirmedBookContentKindStore(defaults: defaults)
        let store = BookRuntimeKindStore(
            defaults: defaults,
            overrideStore: overrideStore,
            confirmedStore: confirmedStore
        )
        let sourceID = "text-default-alias"
        let detailURL = "https://example.com/book/detail"
        let catalogURL = "https://example.com/book/catalog"

        // 详情记漫画，再按已有别名方法补挂到目录地址。
        store.record(sourceType: "comic", sourceID: sourceID, urls: [detailURL], sourceDefaultType: "text")
        XCTAssertEqual(store.aliasScriptDeclaredType(sourceID: sourceID, urls: [detailURL, catalogURL]), "comic")
        XCTAssertEqual(store.scriptDeclaredSourceType(sourceID: sourceID, urls: [catalogURL]), "comic")
        XCTAssertEqual(
            store.resolvedSourceType(sourceID: sourceID, urls: [detailURL, catalogURL], fallbackSourceType: "text"),
            "comic"
        )

        // 下一轮搜索显式把详情声明回默认文字：详情与已补挂的目录别名一起失效。
        store.record(sourceType: "text", sourceID: sourceID, urls: [detailURL], sourceDefaultType: "text")
        XCTAssertNil(store.scriptDeclaredSourceType(sourceID: sourceID, urls: [detailURL]))
        XCTAssertNil(store.scriptDeclaredSourceType(sourceID: sourceID, urls: [catalogURL]))
        XCTAssertEqual(
            store.resolvedSourceType(sourceID: sourceID, urls: [detailURL, catalogURL], fallbackSourceType: "text"),
            "text"
        )
        // 随后的补挂不能把旧漫画从目录地址写回详情地址。
        XCTAssertNil(store.aliasScriptDeclaredType(sourceID: sourceID, urls: [detailURL, catalogURL]))
        XCTAssertEqual(
            store.resolvedSourceType(sourceID: sourceID, urls: [catalogURL, detailURL], fallbackSourceType: "text"),
            "text"
        )

        // 手动覆盖与正文确认不受整组清除影响，仍保持更高优先级。
        overrideStore.set(.audio, sourceID: sourceID)
        XCTAssertEqual(store.sourceType(sourceID: sourceID, urls: [catalogURL, detailURL]), "audio")
        overrideStore.set(.auto, sourceID: sourceID)
        confirmedStore.record(.comic, sourceID: sourceID, bookID: detailURL)
        XCTAssertEqual(store.sourceType(sourceID: sourceID, urls: [catalogURL, detailURL]), "comic")

        // 新的显式声明同样作用于整组别名地址。
        let otherSource = "text-default-alias-update"
        let otherDetail = "https://example.com/book/other-detail"
        let otherCatalog = "https://example.com/book/other-catalog"
        store.record(sourceType: "comic", sourceID: otherSource, urls: [otherDetail], sourceDefaultType: "text")
        XCTAssertEqual(store.aliasScriptDeclaredType(sourceID: otherSource, urls: [otherDetail, otherCatalog]), "comic")
        store.record(sourceType: "audio", sourceID: otherSource, urls: [otherDetail], sourceDefaultType: "text")
        XCTAssertEqual(store.scriptDeclaredSourceType(sourceID: otherSource, urls: [otherDetail]), "audio")
        XCTAssertEqual(store.scriptDeclaredSourceType(sourceID: otherSource, urls: [otherCatalog]), "audio")
    }
}
