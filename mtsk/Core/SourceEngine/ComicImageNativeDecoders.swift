//
//  ComicImageNativeDecoders.swift
//  mtsk
//
//  漫画图片原生解码器注册表。
//
//  背景：`ruleContent.imageDecode` 历史上只承载 JS 脚本（字节级变换）。
//  有些站点（如禁漫 JM、肉漫屋）的图片乱序需要真正的位图重排，JS 沙箱没有
//  Bitmap/Canvas 能力，只能由原生代码完成。为了让书源仍用一个字段表达，
//  这里把 imageDecode 的取值分成两类：
//    - 命中注册表标识（如 `jm-scramble`）或参数化规则（`slice-scramble?...`）
//      → 交给原生解码器；
//    - 其余非空文本 → 仍按 JS 脚本执行。
//  调用方只依赖 `ComicImageDecodePlan`，不再各自比较字符串。
//

import Foundation

/// 原生图片解码器：把下载到的字节还原成可直接显示的图片字节。
/// 无法处理（尺寸过小、GIF、非目标站点）时原样返回输入，不做失败判定。
protocol ComicImageNativeDecoder: Sendable {
    /// 对应 `imageDecode` 的取值标识（不含前导 `@`）。
    var identifier: String { get }
    func decode(_ data: Data, imageURL: String) -> Data
}

/// 已注册的原生解码器。新增站点只需在此登记，书源用标识即可启用。
enum ComicImageNativeDecoderRegistry {
    /// 固定标识的原生解码器（identifier 为常量）。
    private static let decoders: [any ComicImageNativeDecoder] = [
        JMScrambleNativeDecoder(),
    ]

    static func decoder(identifier: String) -> (any ComicImageNativeDecoder)? {
        let trimmed = identifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let lowercased = trimmed.lowercased()
        if let exact = decoders.first(where: { $0.identifier.lowercased() == lowercased }) {
            return exact
        }
        // 参数化规则：标识本身就是完整规则（如 slice-scramble?when=...&rows=...）。
        if let sliceRule = SliceScrambleRule(raw: trimmed) {
            return SliceScrambleNativeDecoder(rule: sliceRule)
        }
        return nil
    }

    /// 按 `imageDecode` 原文查找（兼容 `@jm-scramble` / `@slice-scramble?...` 写法）。
    static func decoder(forRule rule: String?) -> (any ComicImageNativeDecoder)? {
        guard let normalized = normalizedRule(rule) else { return nil }
        return decoder(identifier: normalized)
    }

    static func normalizedRule(_ rule: String?) -> String? {
        var text = rule?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !text.isEmpty else { return nil }
        if text.hasPrefix("@") {
            text = String(text.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return text.isEmpty ? nil : text
    }
}

/// 单次图片加载的解码计划：原文（缓存盐 / 请求版本）、JS 脚本、原生解码器三选一。
struct ComicImageDecodePlan: Sendable, Equatable {
    /// `imageDecode` 原文（归一化前），参与缓存盐与请求版本，保证规则变化即失效。
    let raw: String?
    /// 需要交给 JS 执行的脚本；原生解码或空规则时为 nil。
    let script: String?
    /// 命中的原生解码器标识；未命中时为 nil。
    let nativeDecoderIdentifier: String?

    static let none = ComicImageDecodePlan(raw: nil, script: nil, nativeDecoderIdentifier: nil)

    init(raw: String?) {
        let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if let native = ComicImageNativeDecoderRegistry.decoder(forRule: trimmed) {
            // 原生标识归一化为注册表里的规范写法（`@jm-scramble` → `jm-scramble`，
            // 参数化规则 → 参数有序的规范形式），同时保证等价写法得到同一缓存盐。
            self.raw = native.identifier
            self.script = nil
            self.nativeDecoderIdentifier = native.identifier
        } else {
            self.raw = trimmed.isEmpty ? nil : trimmed
            self.script = trimmed.isEmpty ? nil : trimmed
            self.nativeDecoderIdentifier = nil
        }
    }

    /// 私有全参构造，避免外部拼出不一致的组合。
    private init(raw: String?, script: String?, nativeDecoderIdentifier: String?) {
        self.raw = raw
        self.script = script
        self.nativeDecoderIdentifier = nativeDecoderIdentifier
    }

    var nativeDecoder: (any ComicImageNativeDecoder)? {
        nativeDecoderIdentifier.flatMap { ComicImageNativeDecoderRegistry.decoder(identifier: $0) }
    }

    var hasScript: Bool { script != nil }

    /// 缓存键盐值：沿用原文，空与 nil 等价。
    var salt: String { raw ?? "" }

    /// 日志用的短标识。
    var logLabel: String {
        if let nativeDecoderIdentifier { return nativeDecoderIdentifier }
        return hasScript ? "script" : "none"
    }
}

/// 禁漫 JM：章节图片按横向条带乱序，交给 `JMImageDescrambler` 还原。
struct JMScrambleNativeDecoder: ComicImageNativeDecoder {
    let identifier = JMImageDescrambler.ruleMarker

    func decode(_ data: Data, imageURL: String) -> Data {
        JMImageDescrambler.descrambleIfNeeded(data: data, imageURL: imageURL)
    }
}

// SliceScrambleNativeDecoder（通用 slice-scramble 规则）定义在 SliceImageDescrambler.swift。
