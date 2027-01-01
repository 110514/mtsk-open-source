//
//  ComicUpscaleModel.swift
//  mtsk
//
//  P5 超分的 Core ML 封装：固定 tile 的三通道彩色增强。一个实例对应一条
//  ComicUpscaleModelSpec，只认 tile 尺寸，与整页大小无关，因此同规格的所有页面
//  共用一个实例；分块计划由调用方传入。模型缺失或输入边长与计划不符时
//  `make` 返回 nil，调用方保持普通图。
//

import CoreML
import Foundation

enum ComicUpscaleError: Error {
    case invalidInput
    case predictionFailed
}

actor ComicUpscaleModel {
    /// 这条实例对应的规格：资源名与 tile 边长都由它给出。
    let spec: ComicUpscaleModelSpec

    private let model: MLModel
    private let inputName: String
    private let outputName: String
    /// 模型固定输入边长；读不到约束时为 0，表示不校验。
    private let inputSide: Int
    private var inputBuffer: [Float] = []
    private var outputBuffer: [Float] = []
    private var bufferTileSize = 0

    /// 优先用构建期编译好的 .mlmodelc。Windows 的 xcross 构包只有 .mlpackage，
    /// 首次加载时在设备上编译一次，把产物缓存到 Caches 供后续启动复用。
    private static func modelURL(_ spec: ComicUpscaleModelSpec, _ bundle: Bundle) -> URL? {
        if let compiled = bundle.url(forResource: spec.resourceName, withExtension: "mlmodelc") {
            return compiled
        }
        guard let package = bundle.url(forResource: spec.resourceName, withExtension: "mlpackage") else {
            return nil
        }
        let cached = cachedModelURL(spec)
        if FileManager.default.fileExists(atPath: cached.path) { return cached }
        guard let compiled = try? MLModel.compileModel(at: package) else { return nil }
        // compileModel 返回的是临时目录，复制到固定位置才能跨启动复用。
        try? FileManager.default.removeItem(at: cached)
        do {
            try FileManager.default.copyItem(at: compiled, to: cached)
            return cached
        } catch {
            return compiled
        }
    }

    private static func cachedModelURL(_ spec: ComicUpscaleModelSpec) -> URL {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        return base.appendingPathComponent("\(spec.resourceName).mlmodelc", isDirectory: true)
    }

    static func make(spec: ComicUpscaleModelSpec, bundle: Bundle = .main) -> ComicUpscaleModel? {
        guard let url = modelURL(spec, bundle) else { return nil }
        let configuration = MLModelConfiguration()
        configuration.computeUnits = .all
        guard let model = try? MLModel(contentsOf: url, configuration: configuration) else { return nil }
        let description = model.modelDescription
        guard let input = description.inputDescriptionsByName.first,
              let output = description.outputDescriptionsByName.first else { return nil }
        let side = input.value.multiArrayConstraint?.shape.last?.intValue ?? 0
        return ComicUpscaleModel(model: model, spec: spec,
                                 inputName: input.key, outputName: output.key, inputSide: side)
    }

    private init(model: MLModel, spec: ComicUpscaleModelSpec,
                 inputName: String, outputName: String, inputSide: Int) {
        self.model = model
        self.spec = spec
        self.inputName = inputName
        self.outputName = outputName
        self.inputSide = inputSide
    }

    /// 整页增强：rgba 是源页 8 位像素，尺寸必须与计划一致。
    /// 取消或预测失败时抛错，调用方丢弃结果、保留普通图。
    func upscale(plan: ComicUpscalePlan, rgba: [UInt8],
                 isCancelled: @Sendable () -> Bool = { false }) throws -> [UInt8] {
        guard inputSide == 0 || inputSide == plan.tileSize,
              rgba.count == plan.sourceWidth * plan.sourceHeight * 4,
              let planes = ComicUpscaleColor.planarRGB(rgba: rgba) else {
            throw ComicUpscaleError.invalidInput
        }
        prepareBuffers(plan)
        var canvas = [Float](repeating: 0, count: plan.outputWidth * plan.outputHeight
                             * ComicUpscalePlan.channelCount)
        let inputCapacity = plan.tileSize * plan.tileSize * ComicUpscalePlan.channelCount
        for tile in plan.tiles {
            if isCancelled() { throw CancellationError() }
            // 每块都要先清零：补边区域必须是 0，不能带上上一块的残留。
            for index in 0..<inputCapacity { inputBuffer[index] = 0 }
            guard plan.fillTileInput(tile, planes: planes, into: &inputBuffer) else {
                throw ComicUpscaleError.invalidInput
            }
            let input = try makeInput(plan)
            let provider = try MLDictionaryFeatureProvider(dictionary: [inputName: input])
            guard let value = try model.prediction(from: provider)
                .featureValue(for: outputName)?.multiArrayValue else {
                throw ComicUpscaleError.predictionFailed
            }
            let capacity = plan.modelOutputSide * plan.modelOutputSide * ComicUpscalePlan.channelCount
            try copy(value, into: &outputBuffer, capacity: capacity)
            guard plan.place(tile, modelOutput: outputBuffer, into: &canvas) else {
                throw ComicUpscaleError.invalidInput
            }
        }
        guard let result = ComicUpscaleColor.interleavedRGBA(planes: canvas) else {
            throw ComicUpscaleError.invalidInput
        }
        return result
    }

    private func prepareBuffers(_ plan: ComicUpscalePlan) {
        guard bufferTileSize != plan.tileSize else { return }
        bufferTileSize = plan.tileSize
        let inputCount = plan.tileSize * plan.tileSize * ComicUpscalePlan.channelCount
        let outputCount = plan.modelOutputSide * plan.modelOutputSide * ComicUpscalePlan.channelCount
        inputBuffer = [Float](repeating: 0, count: inputCount)
        outputBuffer = [Float](repeating: 0, count: outputCount)
    }

    private func makeInput(_ plan: ComicUpscalePlan) throws -> MLMultiArray {
        // 形状 [1, 3, side, side]，线性布局即 R、G、B 三个平面依次紧排。
        let shape: [NSNumber] = [1, NSNumber(value: ComicUpscalePlan.channelCount),
                                 NSNumber(value: plan.tileSize), NSNumber(value: plan.tileSize)]
        let array = try MLMultiArray(shape: shape, dataType: .float32)
        // dataPointer 从 iOS 11 起可用；带类型的缓冲指针接口要 iOS 15.4，最低系统是 15.0。
        let count = plan.tileSize * plan.tileSize * ComicUpscalePlan.channelCount
        let destination = array.dataPointer.bindMemory(to: Float32.self, capacity: count)
        inputBuffer.withUnsafeBufferPointer { source in
            if let base = source.baseAddress {
                destination.update(from: base, count: count)
            }
        }
        return array
    }

    private func copy(_ array: MLMultiArray, into destination: inout [Float], capacity: Int) throws {
        guard array.dataType == .float32, array.count == capacity else {
            throw ComicUpscaleError.predictionFailed
        }
        let source = array.dataPointer.bindMemory(to: Float32.self, capacity: capacity)
        destination.withUnsafeMutableBufferPointer { target in
            if let base = target.baseAddress {
                base.update(from: source, count: capacity)
            }
        }
    }
}
