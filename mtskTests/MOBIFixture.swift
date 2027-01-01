import Foundation

/// 合成最小的图片型 MOBI：Palm Database 头 + 一条带 MOBI 标题的头记录，图片按记录顺序排在后面。
/// 导入与阅读的用例都靠它，不依赖真实书档。
enum MOBIFixture {
    /// 记录 0 是带 MOBI 头与标题的头记录，payloads 依次跟在后面。
    /// 返回的文件在它自己的临时目录里，调用方负责删掉父目录。
    static func assemble(payloads: [[UInt8]], title: String) throws -> URL {
        let titleBytes = Array(title.utf8)
        var header = [UInt8](repeating: 0, count: 0xE8 + titleBytes.count)
        put16(1, at: 0, into: &header)
        put32(payloads.first?.count ?? 0, at: 4, into: &header)
        put16(1, at: 8, into: &header)
        putASCII("MOBI", at: 16, into: &header)
        put32(0xE8, at: 20, into: &header)
        put32(2, at: 24, into: &header)
        put32(65001, at: 28, into: &header)
        put32(0xE8, at: 0x54, into: &header)
        put32(titleBytes.count, at: 0x58, into: &header)
        for (index, byte) in titleBytes.enumerated() { header[0xE8 + index] = byte }

        let records = [header] + payloads
        var cursor = 78 + records.count * 8
        var file = [UInt8](repeating: 0, count: 78)
        putASCII("BOOK", at: 60, into: &file)
        putASCII("MOBI", at: 64, into: &file)
        put16(records.count, at: 76, into: &file)
        for record in records {
            var entry = [UInt8](repeating: 0, count: 8)
            put32(cursor, at: 0, into: &entry)
            file += entry
            cursor += record.count
        }
        for record in records { file += record }

        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("mobi-fixture-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent("fixture.mobi")
        try Data(file).write(to: url)
        return url
    }

    /// 带 SOF0 的 JPEG：解析器要能从里面读出宽度。
    static func jpeg(width: Int, height: Int, fill: UInt8) -> [UInt8] {
        var bytes: [UInt8] = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10]
        bytes += [UInt8](repeating: 0, count: 14)
        bytes += [0xFF, 0xC0, 0x00, 0x11, 0x08]
        bytes += [UInt8((height >> 8) & 0xFF), UInt8(height & 0xFF), UInt8((width >> 8) & 0xFF), UInt8(width & 0xFF)]
        bytes += [0x03, 0x01, 0x11, 0x00, 0x02, 0x11, 0x00, 0x03, 0x11, 0x00]
        bytes += [UInt8](repeating: fill, count: 200)
        bytes += [0xFF, 0xD9]
        return bytes
    }

    /// 带 IHDR 的 PNG：宽度写在 IHDR 里。
    static func png(width: Int, height: Int, fill: UInt8) -> [UInt8] {
        var bytes: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        bytes += [0, 0, 0, 13]
        bytes += Array("IHDR".utf8)
        for shift in [24, 16, 8, 0] { bytes.append(UInt8((width >> shift) & 0xFF)) }
        for shift in [24, 16, 8, 0] { bytes.append(UInt8((height >> shift) & 0xFF)) }
        bytes += [8, 2, 0, 0, 0]
        bytes += [0, 0, 0, 0]
        bytes += [UInt8](repeating: fill, count: 120)
        return bytes
    }

    private static func put16(_ value: Int, at offset: Int, into bytes: inout [UInt8]) {
        bytes[offset] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 1] = UInt8(value & 0xFF)
    }

    private static func put32(_ value: Int, at offset: Int, into bytes: inout [UInt8]) {
        bytes[offset] = UInt8((value >> 24) & 0xFF)
        bytes[offset + 1] = UInt8((value >> 16) & 0xFF)
        bytes[offset + 2] = UInt8((value >> 8) & 0xFF)
        bytes[offset + 3] = UInt8(value & 0xFF)
    }

    private static func putASCII(_ text: String, at offset: Int, into bytes: inout [UInt8]) {
        for (index, byte) in Array(text.utf8).enumerated() { bytes[offset + index] = byte }
    }
}
