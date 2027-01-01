//
//  ComicUpscaleModelSpec.swift
//  mtsk
//
//  超分可选模型的目录。规格只描述模型与分块相关的差异：包内资源名、tile 边长与
//  相邻块重叠。设置里存的是 id，可用性与缓存指纹都按规格走。
//  目录当前为空：Real-ESRGAN 的三份权重已移除，超分入口因此不显示；
//  接入新模型时在这里补一条规格，面板、判定与缓存指纹都按目录走，调用方不必改。
//

import Foundation

struct ComicUpscaleModelSpec: Equatable, Sendable, Identifiable {
    /// 设置值与缓存指纹里的稳定标识；改名会让旧结果全部失效。
    let id: String
    /// 设置面板里的名字。
    let title: String
    /// 面板里的一行说明：讲清取向，别让人以为名字限制了用途。
    let summary: String
    /// 包内资源名：编译好的 .mlmodelc 与 .mlpackage 都可。
    let resourceName: String
    /// 固定输入边长；模型的输入约束必须与它一致。
    let tileSize: Int
    /// 快速档的相邻块重叠像素。
    let fastMargin: Int
    /// 精细档的相邻块重叠像素。
    let fineMargin: Int

    /// 分块重叠按模型深度取：卷积层越多，边界影响越远，重叠加倍才不露接缝。
    func margin(for tier: ComicUpscaleTier) -> Int {
        switch tier {
        case .fast: return fastMargin
        case .fine: return fineMargin
        }
    }

    /// 模型是否随包提供。未编译的 .mlpackage 也算——首次加载在设备上编译一次。
    func isBundled(in bundle: Bundle = .main) -> Bool {
        bundle.url(forResource: resourceName, withExtension: "mlmodelc") != nil
            || bundle.url(forResource: resourceName, withExtension: "mlpackage") != nil
    }

    /// 随包提供的模型，按目录顺序；设置面板只列这些。
    static func bundled(in bundle: Bundle = .main) -> [ComicUpscaleModelSpec] {
        all.filter { $0.isBundled(in: bundle) }
    }

    static func spec(id: String) -> ComicUpscaleModelSpec? {
        all.first { $0.id == id }
    }
}

extension ComicUpscaleModelSpec {
    /// 目录：当前没有任何模型。
    static let all: [ComicUpscaleModelSpec] = []
    /// 设置键允许的取值。
    static let identifiers: Set<String> = Set(all.map(\.id))
}
