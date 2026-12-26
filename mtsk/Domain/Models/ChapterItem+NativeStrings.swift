import Foundation

extension ChapterItem {
    /// 从缓存解出的整份目录，把字符串换成原生 UTF-8，每章重复带着的同一份地址只留一份存储。
    ///
    /// iOS 15 上 `JSONDecoder` 解出的字符串是惰性桥接的 NSString：之后逐字处理（比较、哈希、规范化）
    /// 每个字节都要调一次 CoreFoundation。SE 上 2452 章的目录建快照要 1.15 秒、按进度定位当前章 0.8 秒。
    /// 这里在后台一次性批量转换，后面每一步都按原生字节走。书山聚合这类书源每章都带一份几百字节的
    /// `data:` 目录/书籍地址，共用存储也省下这部分内存。
    ///
    /// 只改存储，不改内容：去重按原始字节判断，Unicode 规范等价但字节不同的地址仍分开保存。
    static func withNativeStrings(_ chapters: [ChapterItem]) -> [ChapterItem] {
        var pool = NativeStringPool()
        return chapters.map { chapter in
            ChapterItem(
                sourceID: pool.shared(chapter.sourceID),
                title: NativeStringPool.native(chapter.title),
                url: NativeStringPool.native(chapter.url),
                baseUrl: chapter.baseUrl.map { pool.shared($0) },
                detailUrl: chapter.detailUrl.map { pool.shared($0) },
                bookUrl: chapter.bookUrl.map { pool.shared($0) },
                index: chapter.index,
                isVolume: chapter.isVolume,
                updateTime: chapter.updateTime.map(NativeStringPool.native),
                ruleVariables: chapter.ruleVariables,
                volumeTitle: chapter.volumeTitle.map { pool.shared($0) }
            )
        }
    }
}

/// 按原始 UTF-8 字节去重的字符串池。`String` 自己的 `==` 和哈希按 Unicode 规范等价判断，
/// 直接拿它当字典键会把字节不同的两种写法并成一份。
private struct NativeStringPool {
    private struct Key: Hashable {
        let text: String

        static func == (lhs: Key, rhs: Key) -> Bool {
            var left = lhs.text
            var right = rhs.text
            return left.withUTF8 { l in
                right.withUTF8 { r in
                    l.count == r.count && (l.isEmpty || memcmp(l.baseAddress!, r.baseAddress!, l.count) == 0)
                }
            }
        }

        func hash(into hasher: inout Hasher) {
            var native = text
            native.withUTF8 { hasher.combine(bytes: UnsafeRawBufferPointer($0)) }
        }
    }

    private var storage: [Key: String] = [:]

    static func native(_ text: String) -> String {
        var native = text
        native.makeContiguousUTF8()
        return native
    }

    mutating func shared(_ text: String) -> String {
        let key = Key(text: Self.native(text))
        if let existing = storage[key] { return existing }
        storage[key] = key.text
        return key.text
    }
}
