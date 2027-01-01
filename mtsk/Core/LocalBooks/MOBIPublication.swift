//
//  MOBIPublication.swift
//  mtsk
//
//  图片型 MOBI / AZW3 的最小读取：解析 Palm Database 的记录表，按图片魔数挑出图片记录，
//  按记录顺序当作页。文本压缩（PalmDOC / HUFF-CDIC）与索引记录一概不碰——这条入口只服务漫画。
//  纯文件读取，不依赖 UIKit / Core ML，便于单测与复用。
//

import Foundation

/// 图片记录的真实格式；扩展名与系统解码都由它决定。
enum MOBIImageFormat: String, Sendable {
    case jpeg
    case png
    case gif

    /// 写封面文件时用的扩展名。
    var fileExtension: String { self == .jpeg ? "jpg" : rawValue }
}

/// 一页图片在文件里的位置。
struct MOBIImagePage: Equatable, Sendable {
    /// 记录序号，同时就是页序。
    let record: Int
    /// 文件内绝对偏移。
    let offset: Int
    let length: Int
    let format: MOBIImageFormat
}

/// 打开一本 MOBI 的结果：标题与图片记录。
struct MOBIPublicationInfo: Equatable, Sendable {
    let title: String?
    let pages: [MOBIImagePage]
}

enum MOBIPublicationError: LocalizedError {
    case notPalmDatabase
    case unreadable
    case noImages

    var errorDescription: String? {
        switch self {
        case .notPalmDatabase: return "这不是有效的 MOBI / AZW3 文件。"
        case .unreadable: return "文件无法读取，可能已损坏。"
        case .noImages: return "这本 MOBI / AZW3 里没有找到图片，目前只支持图片型漫画。"
        }
    }
}

enum MOBIPublication {
    private static let headerBytes = 78
    private static let recordEntryBytes = 8
    /// 探测图片魔数要读的字节数。
    private static let probeBytes = 12
    /// 读记录 0 的上限：MOBI 头与 EXTH 都在这里，64 KB 足够且不会把整本书读进来。
    private static let headerRecordLimit = 64 * 1024
    /// 单条记录上限，挡住把整段文本记录当图片读进来的情况。
    private static let maximumImageBytes = 32 * 1024 * 1024

    /// 只判断容器类型：Palm Database 且 creator 是 MOBI（或老式 TEXt）。
    static func isMOBIFile(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: headerBytes), header.count == headerBytes else { return false }
        return matches(header, 60, "BOOK") && (matches(header, 64, "MOBI") || matches(header, 64, "TEXt"))
    }

    /// 读记录表、标题与图片记录。图片按记录顺序返回，即阅读顺序。
    static func read(at url: URL) throws -> MOBIPublicationInfo {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw MOBIPublicationError.unreadable }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > UInt64(headerBytes),
              (try? handle.seek(toOffset: 0)) != nil,
              let header = try? handle.read(upToCount: headerBytes), header.count == headerBytes else {
            throw MOBIPublicationError.notPalmDatabase
        }
        guard matches(header, 60, "BOOK"), matches(header, 64, "MOBI") || matches(header, 64, "TEXt") else {
            throw MOBIPublicationError.notPalmDatabase
        }
        let count = readUInt16(header, 76)
        guard count > 0,
              let table = try? handle.read(upToCount: count * recordEntryBytes),
              table.count == count * recordEntryBytes else {
            throw MOBIPublicationError.unreadable
        }
        var offsets: [Int] = []
        offsets.reserveCapacity(count)
        for index in 0..<count {
            offsets.append(readUInt32(table, index * recordEntryBytes))
        }

        let title = readTitle(handle: handle, recordZeroOffset: offsets[0],
                              limit: recordEnd(offsets, 0, Int(size)))

        var pages: [MOBIImagePage] = []
        for index in 0..<count {
            let start = offsets[index]
            let end = recordEnd(offsets, index, Int(size))
            guard start >= headerBytes, end > start else { continue }
            let length = min(end - start, maximumImageBytes)
            guard length >= probeBytes,
                  (try? handle.seek(toOffset: UInt64(start))) != nil,
                  let probe = try? handle.read(upToCount: probeBytes), probe.count == probeBytes,
                  let format = imageFormat(of: probe) else { continue }
            pages.append(MOBIImagePage(record: index, offset: start, length: length, format: format))
        }
        return MOBIPublicationInfo(title: title, pages: droppingTrailingThumbnail(pages, handle: handle))
    }

    /// 读一页图片的原始字节；JPEG / PNG / GIF 原样存储，不需要解码前的转换。
    static func imageData(at url: URL, page: MOBIImagePage) throws -> Data {
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw MOBIPublicationError.unreadable }
        defer { try? handle.close() }
        guard (try? handle.seek(toOffset: UInt64(page.offset))) != nil,
              let data = try? handle.read(upToCount: page.length), !data.isEmpty else {
            throw MOBIPublicationError.unreadable
        }
        return data
    }

    // MARK: - 记录与头部

    /// 一条记录的结束位置：下一条记录的起点，最后一条到文件末尾。
    /// PDB 会在奇数字节记录后补一个对齐字节，多出来的这点尾巴图片解码器会忽略。
    private static func recordEnd(_ offsets: [Int], _ index: Int, _ fileSize: Int) -> Int {
        let next = index + 1 < offsets.count ? offsets[index + 1] : fileSize
        return min(max(next, 0), fileSize)
    }

    /// 标题优先取 MOBI 头的 full name，其次 Palm 的记录库名。
    /// full name 的偏移是相对记录 0 起点算的（Amazon 自产文件与 Calibre 产物都是这样），不是文件绝对偏移。
    private static func readTitle(handle: FileHandle, recordZeroOffset: Int, limit: Int) -> String? {
        if limit > headerBytes,
           (try? handle.seek(toOffset: UInt64(recordZeroOffset))) != nil,
           let record = try? handle.read(upToCount: min(limit, headerRecordLimit)),
           record.count > 0x5C + 4,
           matches(record, 16, "MOBI") {
            let nameOffset = readUInt32(record, 0x54)
            let nameLength = readUInt32(record, 0x58)
            if nameLength > 0, nameLength <= 1024 {
                if (try? handle.seek(toOffset: UInt64(recordZeroOffset + nameOffset))) != nil,
                   let raw = try? handle.read(upToCount: nameLength), raw.count == nameLength,
                   let name = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !name.isEmpty, !name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                    return name
                }
            }
        }
        guard (try? handle.seek(toOffset: 0)) != nil,
              let head = try? handle.read(upToCount: 32), head.count == 32 else { return nil }
        let raw = head.prefix { $0 != 0 }
        guard !raw.isEmpty else { return nil }
        let name = String(data: Data(raw), encoding: .utf8)
            ?? String(data: Data(raw), encoding: .isoLatin1)
        let trimmed = name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return trimmed.isEmpty ? nil : trimmed
    }

    /// 去掉结尾的封面缩略图。
    ///
    /// Amazon 和 Calibre 产的漫画常常在图片记录末尾附一张 168x240 的封面缩略图，它排在正文之后，
    /// 按记录顺序就会被当成最后一页。判据只看几何：结尾处宽度不足其余页宽度中位数的四分之一，
    /// 最多去两页、至少留 5 页。EXTH 的 202（thumbnail 索引）不采用——实测两份真实文件一份差一、
    /// 一份越界，两家产物的索引基准对不上。
    private static func droppingTrailingThumbnail(_ pages: [MOBIImagePage], handle: FileHandle) -> [MOBIImagePage] {
        guard pages.count >= 6 else { return pages }
        let widths = pages.map { pageWidth(handle: handle, page: $0) ?? 0 }
        let known = widths.filter { $0 > 0 }.sorted()
        guard known.count >= 3 else { return pages }
        let median = known[known.count / 2]
        var count = pages.count
        while count > 5, pages.count - count < 2, widths[count - 1] > 0, widths[count - 1] * 4 < median {
            count -= 1
        }
        return count == pages.count ? pages : Array(pages[0..<count])
    }

    /// 图片头里的像素宽度。读不出（少见编码、样本截断）返回 nil，调用方按「不知道」处理。
    private static func pageWidth(handle: FileHandle, page: MOBIImagePage) -> Int? {
        let limit = min(page.length, 64 * 1024)
        guard limit > 8, (try? handle.seek(toOffset: UInt64(page.offset))) != nil,
              let head = try? handle.read(upToCount: limit), head.count > 8 else { return nil }
        switch page.format {
        case .png:
            guard head.count > 24, matches(head, 12, "IHDR") else { return nil }
            return readUInt32(head, 16)
        case .gif:
            return head.count > 10 ? Int(head[6]) | Int(head[7]) << 8 : nil
        case .jpeg:
            var index = 2
            while index + 8 < head.count {
                guard head[index] == 0xFF else { index += 1; continue }
                let marker = head[index + 1]
                if marker == 0xD8 || marker == 0x01 || (0xD0...0xD7).contains(marker) { index += 2; continue }
                if marker == 0xD9 || marker == 0xDA { return nil }
                let length = readUInt16(head, index + 2)
                guard length >= 2 else { return nil }
                if (0xC0...0xCF).contains(marker), marker != 0xC4, marker != 0xC8, marker != 0xCC {
                    return readUInt16(head, index + 7)
                }
                index += 2 + length
            }
            return nil
        }
    }

    private static func imageFormat(of probe: Data) -> MOBIImageFormat? {
        if probe[0] == 0xFF, probe[1] == 0xD8, probe[2] == 0xFF { return .jpeg }
        if probe[0] == 0x89, probe[1] == 0x50, probe[2] == 0x4E, probe[3] == 0x47 { return .png }
        if matches(probe, 0, "GIF8") { return .gif }
        return nil
    }

    private static func matches(_ data: Data, _ offset: Int, _ ascii: String) -> Bool {
        let bytes = Array(ascii.utf8)
        guard offset >= 0, offset + bytes.count <= data.count else { return false }
        for (index, byte) in bytes.enumerated() where data[offset + index] != byte { return false }
        return true
    }

    private static func readUInt16(_ data: Data, _ offset: Int) -> Int {
        guard offset >= 0, offset + 1 < data.count else { return 0 }
        return Int(data[offset]) << 8 | Int(data[offset + 1])
    }

    private static func readUInt32(_ data: Data, _ offset: Int) -> Int {
        guard offset >= 0, offset + 3 < data.count else { return 0 }
        return Int(data[offset]) << 24 | Int(data[offset + 1]) << 16
            | Int(data[offset + 2]) << 8 | Int(data[offset + 3])
    }
}
