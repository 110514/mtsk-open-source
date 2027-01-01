//
//  ComicUpscaleCoordinator.swift
//  mtsk
//
//  超分的显示侧调度：普通图先上屏，这里在后台补一张增强图，就绪后交给调用方
//  原位替换。每个模型只加载一次，结果按「模型版本 + 档位 + 页身份 + 源像素尺寸」缓存。
//

import UIKit

enum ComicUpscaleImage {
    /// 把显示用图片画进 8 位 RGBA（sRGB）缓冲，供三通道平面拆分。
    static func rgba8(from image: UIImage) -> (bytes: [UInt8], width: Int, height: Int)? {
        guard let cgImage = image.cgImage else { return nil }
        let width = cgImage.width
        let height = cgImage.height
        guard width > 0, height > 0,
              width * height <= ComicUpscalePolicy.maximumSourcePixels else { return nil }
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { buffer -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: buffer.baseAddress, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4, space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return false
            }
            // 已经是源尺寸，避免再次插值。
            context.interpolationQuality = .none
            context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
            return true
        }
        return drawn ? (bytes, width, height) : nil
    }

    /// 增强结果转回显示图片；像素翻倍但点尺寸与原图一致，行高和排版不受影响。
    static func image(fromRGBA bytes: [UInt8], width: Int, height: Int, scale: CGFloat) -> UIImage? {
        guard width > 0, height > 0, bytes.count == width * height * 4,
              let space = CGColorSpace(name: CGColorSpace.sRGB),
              let provider = CGDataProvider(data: Data(bytes) as CFData),
              let cgImage = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                                    bytesPerRow: width * 4, space: space,
                                    bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                                    provider: provider, decode: nil, shouldInterpolate: false,
                                    intent: .defaultIntent) else { return nil }
        return UIImage(cgImage: cgImage, scale: scale, orientation: .up)
    }
}

/// 串行执行整页增强，按页缓存结果。模型缺失时 `isAvailable` 恒为 false。
@MainActor
final class ComicUpscaleCoordinator {
    static let shared = ComicUpscaleCoordinator()

    /// 按模型 id 缓存实例：换模型不用重新加载上一次那个。
    private var models: [String: ComicUpscaleModel] = [:]
    private var loadingModels: [String: Task<ComicUpscaleModel?, Never>] = [:]
    private let cache = NSCache<NSString, UIImage>()
    private var tasks: [String: Task<Void, Never>] = [:]

    private init() {
        cache.countLimit = 8
        cache.totalCostLimit = 64 * 1024 * 1024
    }

    /// 包内有没有任何一个可用模型；真正加载（本地构包首次还要编译）推迟到第一次增强，在后台做。
    var isAvailable: Bool { !ComicUpscaleModelSpec.bundled().isEmpty }

    /// 已完成的增强图；命中时引擎直接替换，不必再等一轮推理。档位与模型都进键，换哪个都不串图。
    func cachedImage(forPageID pageID: String, image: UIImage, tier: ComicUpscaleTier,
                     spec: ComicUpscaleModelSpec) -> UIImage? {
        guard let cgImage = image.cgImage else { return nil }
        return cache.object(forKey: key(pageID: pageID, width: cgImage.width, height: cgImage.height,
                                        tier: tier, spec: spec) as NSString)
    }

    /// 后台按档位与模型增强同一张已显示的图；完成回调在主线程，调用方自行核对页身份与开关。
    func enhance(image: UIImage, pageID: String, tier: ComicUpscaleTier,
                 spec: ComicUpscaleModelSpec,
                 completion: @escaping (UIImage) -> Void) {
        guard let cgImage = image.cgImage,
              let plan = ComicUpscalePlan.plan(sourceWidth: cgImage.width, sourceHeight: cgImage.height,
                                               tier: tier, spec: spec),
              spec.isBundled() else { return }
        let key = key(pageID: pageID, width: cgImage.width, height: cgImage.height, tier: tier, spec: spec)
        if let cached = cache.object(forKey: key as NSString) {
            completion(cached)
            return
        }
        guard tasks[key] == nil else { return }
        let scale = image.scale
        tasks[key] = Task { [weak self] in
            defer { self?.tasks[key] = nil }
            guard let model = await self?.loadedModel(spec: spec), !Task.isCancelled else { return }
            // 像素转换和推理都不占主线程；模型 actor 保证同一时刻只跑一块。
            let bytes = await Task.detached(priority: .utility) {
                ComicUpscaleImage.rgba8(from: image)
            }.value
            guard let bytes, !Task.isCancelled,
                  let output = try? await model.upscale(plan: plan, rgba: bytes.bytes,
                                                        isCancelled: { Task.isCancelled }),
                  !Task.isCancelled,
                  // 像素翻倍、点尺寸不变：UIImage.scale 同步乘上倍率，行高与排版沿用原图。
                  let enhanced = ComicUpscaleImage.image(fromRGBA: output, width: plan.outputWidth,
                                                         height: plan.outputHeight,
                                                         scale: scale * CGFloat(plan.scale)) else {
                return
            }
            self?.store(enhanced, key: key)
            completion(enhanced)
        }
    }

    func cancelAll() {
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
    }

    private func store(_ image: UIImage, key: String) {
        let pixels = image.size.width * image.scale * image.size.height * image.scale
        cache.setObject(image, forKey: key as NSString, cost: Int(max(pixels, 1)) * 4)
    }

    /// 每条规格首次调用在后台编译并加载模型，之后复用实例；并发调用共享同一个加载任务。
    private func loadedModel(spec: ComicUpscaleModelSpec) async -> ComicUpscaleModel? {
        if let model = models[spec.id] { return model }
        if let loading = loadingModels[spec.id] { return await loading.value }
        let loading = Task.detached(priority: .utility) { ComicUpscaleModel.make(spec: spec) }
        loadingModels[spec.id] = loading
        let loaded = await loading.value
        loadingModels[spec.id] = nil
        models[spec.id] = loaded
        return loaded
    }

    private func key(pageID: String, width: Int, height: Int, tier: ComicUpscaleTier,
                     spec: ComicUpscaleModelSpec) -> String {
        ComicUpscalePolicy.cacheKey(pageID: pageID, width: width, height: height,
                                     tier: tier, model: spec)
    }
}
