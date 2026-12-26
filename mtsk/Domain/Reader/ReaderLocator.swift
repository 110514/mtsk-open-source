//
//  ReaderLocator.swift
//  mtsk
//
//  Created by Codex on 2026/5/3.
//

import Foundation

enum ReaderReadingMode: String, Codable, Hashable, Sendable {
    case paged
    case verticalScroll
}

public enum ReaderChapterDirection: Int, Equatable, Hashable, Sendable {
    case previous = -1
    case next = 1
}

struct ReaderScreenSize: Codable, Hashable, Sendable {
    let width: Double
    let height: Double

    static let zero = ReaderScreenSize(width: 0, height: 0)

    var isUsable: Bool {
        width > 0 && height > 0
    }
}
struct ReaderLocator: Codable, Hashable, Identifiable, Sendable {
    var id: String { "\(bookID)::\(chapterID)::\(updatedAt.timeIntervalSince1970)" }

    let bookID: String
    let sourceID: String
    let chapterID: String
    let chapterURL: String
    let chapterTitle: String
    let chapterIndex: Int
    let paragraphIndex: Int
    let textOffset: Int
    let scrollOffset: Double
    let pageIndex: Int
    let totalPages: Int
    let progressPercent: Double
    let fontSize: Double
    let lineHeight: Double
    let screenSize: ReaderScreenSize
    let readingMode: ReaderReadingMode
    let updatedAt: Date

    static func legacy(
        bookID: String,
        sourceID: String,
        chapterID: String,
        chapterURL: String,
        chapterTitle: String,
        chapterIndex: Int,
        offset: Double,
        updatedAt: Date
    ) -> ReaderLocator {
        let pageIndex = max(Int(offset.rounded()), 0)
        return ReaderLocator(
            bookID: bookID,
            sourceID: sourceID,
            chapterID: chapterID,
            chapterURL: chapterURL,
            chapterTitle: chapterTitle,
            chapterIndex: max(chapterIndex, 0),
            paragraphIndex: 0,
            textOffset: 0,
            scrollOffset: offset,
            pageIndex: pageIndex,
            totalPages: 1,
            progressPercent: 0,
            fontSize: 0,
            lineHeight: 0,
            screenSize: .zero,
            readingMode: .paged,
            updatedAt: updatedAt
        )
    }
}

struct ReaderScrollSublinePosition: Codable, Equatable, Hashable, Sendable {
    let lineOffsetFraction: Double?
    let chapterHeaderOffset: Double?
    let layoutSignature: String?

    static func sanitizeLineOffsetFraction(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return min(max(value, 0), 0.99)
    }

    static func sanitizeChapterHeaderOffset(_ value: Double?) -> Double? {
        guard let value, value.isFinite else { return nil }
        return max(value, 0)
    }

    static func quantizedLineOffsetFraction(_ value: Double?) -> Int? {
        guard let safe = sanitizeLineOffsetFraction(value) else { return nil }
        return Int((safe * 100).rounded())
    }

    static func quantizedChapterHeaderOffset(_ value: Double?) -> Int? {
        guard let safe = sanitizeChapterHeaderOffset(value) else { return nil }
        return Int((safe * 2).rounded())
    }

    static func normalized(
        lineOffsetFraction: Double?,
        chapterHeaderOffset: Double?,
        layoutSignature: String?
    ) -> ReaderScrollSublinePosition? {
        let safeHeader = sanitizeChapterHeaderOffset(chapterHeaderOffset)
        let safeFraction = safeHeader != nil ? nil : sanitizeLineOffsetFraction(lineOffsetFraction)
        guard safeHeader != nil || safeFraction != nil else { return nil }
        let normalizedSignature = layoutSignature.flatMap { $0.isEmpty ? nil : $0 }
        return ReaderScrollSublinePosition(
            lineOffsetFraction: safeFraction,
            chapterHeaderOffset: safeHeader,
            layoutSignature: normalizedSignature
        )
    }

    func resolved(matching currentLayoutSignature: String) -> (lineOffsetFraction: Double?, chapterHeaderOffset: Double?) {
        guard !currentLayoutSignature.isEmpty,
              let savedSignature = layoutSignature,
              savedSignature == currentLayoutSignature else {
            return (nil, nil)
        }
        if let safeHeader = Self.sanitizeChapterHeaderOffset(chapterHeaderOffset) {
            return (nil, safeHeader)
        }
        if let safeFraction = Self.sanitizeLineOffsetFraction(lineOffsetFraction) {
            return (safeFraction, nil)
        }
        return (nil, nil)
    }

    static func makeLayoutSignature(
        fontName: String,
        fontSize: Double,
        lineSpacing: Double,
        paragraphSpacing: Double,
        wordSpacing: Double,
        fontWeight: Double,
        headIndentCharacters: Double,
        alignmentRaw: Int,
        horizontalPadding: Double,
        titleFontSizeOffset: Double,
        titleFontWeight: Double,
        titleLineSpacing: Double,
        titleTopSpacing: Double,
        titleBottomSpacing: Double,
        screenWidth: Double,
        contentRevision: String
    ) -> String {
        let widthInt = Int((screenWidth * 2).rounded())
        return [
            fontName,
            String(format: "%.2f", fontSize),
            String(format: "%.2f", lineSpacing),
            String(format: "%.2f", paragraphSpacing),
            String(format: "%.2f", wordSpacing),
            String(format: "%.2f", fontWeight),
            String(format: "%.2f", headIndentCharacters),
            String(alignmentRaw),
            String(format: "%.2f", horizontalPadding),
            String(format: "%.2f", titleFontSizeOffset),
            String(format: "%.2f", titleFontWeight),
            String(format: "%.2f", titleLineSpacing),
            String(format: "%.2f", titleTopSpacing),
            String(format: "%.2f", titleBottomSpacing),
            String(widthInt),
            contentRevision
        ].joined(separator: "|")
    }
}

struct ReaderPageLocation: Hashable, Sendable {
    let pageIndex: Int
    let totalPages: Int
    let paragraphIndex: Int
    let textOffset: Int
    let progressPercent: Double
    let screenSize: ReaderScreenSize
    let pageText: String
    let lineOffsetFraction: Double?
    let chapterHeaderOffset: Double?

    init(
        pageIndex: Int,
        totalPages: Int,
        paragraphIndex: Int,
        textOffset: Int,
        progressPercent: Double,
        screenSize: ReaderScreenSize,
        pageText: String,
        lineOffsetFraction: Double? = nil,
        chapterHeaderOffset: Double? = nil
    ) {
        self.pageIndex = pageIndex
        self.totalPages = totalPages
        self.paragraphIndex = paragraphIndex
        self.textOffset = textOffset
        self.progressPercent = progressPercent
        self.screenSize = screenSize
        self.pageText = pageText
        self.lineOffsetFraction = ReaderScrollSublinePosition.sanitizeLineOffsetFraction(lineOffsetFraction)
        self.chapterHeaderOffset = ReaderScrollSublinePosition.sanitizeChapterHeaderOffset(chapterHeaderOffset)
    }

    static let initial = ReaderPageLocation(
        pageIndex: 0,
        totalPages: 1,
        paragraphIndex: 0,
        textOffset: 0,
        progressPercent: 0,
        screenSize: .zero,
        pageText: ""
    )
}

struct ReaderProgressUpdate: Hashable, Sendable {
    let pageIndex: Int
    let totalPages: Int
    let paragraphIndex: Int
    let textOffset: Int
    let scrollOffset: Double
    let progressPercent: Double
    let fontSize: Double
    let lineHeight: Double
    let screenSize: ReaderScreenSize
    let readingMode: ReaderReadingMode
    let lineOffsetFraction: Double?
    let chapterHeaderOffset: Double?
    let layoutSignature: String?

    init(
        pageIndex: Int,
        totalPages: Int,
        paragraphIndex: Int,
        textOffset: Int,
        scrollOffset: Double,
        progressPercent: Double,
        fontSize: Double,
        lineHeight: Double,
        screenSize: ReaderScreenSize,
        readingMode: ReaderReadingMode,
        lineOffsetFraction: Double? = nil,
        chapterHeaderOffset: Double? = nil,
        layoutSignature: String? = nil
    ) {
        self.pageIndex = pageIndex
        self.totalPages = totalPages
        self.paragraphIndex = paragraphIndex
        self.textOffset = textOffset
        self.scrollOffset = scrollOffset
        self.progressPercent = progressPercent
        self.fontSize = fontSize
        self.lineHeight = lineHeight
        self.screenSize = screenSize
        self.readingMode = readingMode
        let safeHeader = ReaderScrollSublinePosition.sanitizeChapterHeaderOffset(chapterHeaderOffset)
        self.chapterHeaderOffset = safeHeader
        self.lineOffsetFraction = safeHeader != nil ? nil : ReaderScrollSublinePosition.sanitizeLineOffsetFraction(lineOffsetFraction)
        self.layoutSignature = layoutSignature.flatMap { $0.isEmpty ? nil : $0 }
    }

    static func progressPercent(pageIndex: Int, totalPages: Int) -> Double {
        guard totalPages > 1 else { return 0 }
        return min(max(Double(pageIndex) / Double(totalPages - 1), 0), 1)
    }
}
