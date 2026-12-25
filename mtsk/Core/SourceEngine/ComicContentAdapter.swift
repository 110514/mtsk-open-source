//
//  ComicContentAdapter.swift
//  mtsk
//
//  PR-2：ChapterContentModel → ComicChapterManifest。
//  只做结构转换：不下载、不解码、不等待（下载/解码归 PR-3 管线）。
//  输入必须是没有经过内联图片解码的正文（manifest 管线经 TaskLocal 关闭解码），
//  否则原文引用已被本地文件地址替换，清单将失去真实请求地址。
//

import Foundation

/// 漫画清单构建失败（结构化诊断）。
enum ComicManifestError: Error, Equatable, Sendable {
    /// 上游章节解析失败或正文为空。
    case emptyContent
    /// 有正文但无图片（可能是纯文字章节，调用方决定是否回退文字阅读）。
    case noImagesFound
}

enum ComicContentAdapter {
    /// 内容版本：FNV-1a 64（与 ReaderContentFingerprint 同算法，Core 侧独立实现，
    /// 避免 Core 依赖 Presentation 层）。
    static func revision(for rawContent: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        let prime: UInt64 = 0x100000001b3
        for byte in rawContent.utf8 {
            hash ^= UInt64(byte)
            hash &*= prime
        }
        return "\(rawContent.utf8.count)-\(String(hash, radix: 16))"
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty else { return nil }
        return trimmed
    }

    /// 从章节正文构建清单。图片顺序 = 文档顺序；重复保留；data: 透传。
    static func makeManifest(
        bookID: String,
        sourceID: String,
        chapterID: String,
        chapterURL: String,
        chapterIndex: Int,
        title: String,
        rawContent: String?,
        finalURL: String?,
        decodePlan: ComicImageDecodePlan,
        displayHintRaw: String?,
        fetchedAt: Date = Date()
    ) -> Result<ComicChapterManifest, ComicManifestError> {
        guard let rawContent,
              !rawContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.emptyContent)
        }
        let baseURL = nonEmpty(finalURL) ?? chapterURL
        switch ComicImageListExtractor.extract(from: rawContent, chapterURL: baseURL) {
        case .failure(.emptyContent):
            return .failure(.emptyContent)
        case .failure(.noImagesFound):
            return .failure(.noImagesFound)
        case .success(let references):
            let pages = references.enumerated().map { index, ref in
                ComicPage(
                    pageID: ComicChapterManifest.pageID(chapterID: chapterID, pageIndex: index),
                    pageIndex: index,
                    resource: ComicImageResource(
                        originalReference: ref.originalReference,
                        resolvedURL: ref.resolvedURL,
                        hasRequestOptions: ref.hasRequestOptions,
                        isDataURL: ref.isDataURL
                    )
                )
            }
            return .success(ComicChapterManifest(
                bookID: bookID,
                sourceID: sourceID,
                chapterID: chapterID,
                chapterURL: chapterURL,
                chapterIndex: chapterIndex,
                title: title,
                revision: revision(for: rawContent),
                pages: pages,
                decodeScript: decodePlan.script,
                decodeNativeDecoder: decodePlan.nativeDecoderIdentifier,
                displayHintRaw: nonEmpty(displayHintRaw),
                blocks: pages.map { ComicContentBlock.image(pageIndex: $0.pageIndex) },
                fetchedAt: fetchedAt,
                finalURL: nonEmpty(finalURL)
            ))
        }
    }
}
