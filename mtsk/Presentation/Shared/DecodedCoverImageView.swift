//
//  DecodedCoverImageView.swift
//  mtsk
//
//  Created by Codex on 2026/5/6.
//

import SwiftUI

struct CoverImageDependencies {
    let coverStore: CoverStore
    let sourceRepository: SQLiteSourceRepository
    let legadoImageDecoder: @MainActor () -> LegadoImageDecoder?
}

private struct CoverImageDependenciesKey: EnvironmentKey {
    static let defaultValue: CoverImageDependencies? = nil
}

extension EnvironmentValues {
    var coverImageDependencies: CoverImageDependencies? {
        get { self[CoverImageDependenciesKey.self] }
        set { self[CoverImageDependenciesKey.self] = newValue }
    }
}

#if canImport(UIKit)
import UIKit

/// 各封面位最近一次显示的图（泛型视图不能有静态存储属性，放在这里）。
/// 与 `DisplayImageDecoder` 的缓存是同一批对象，但持有引用会延长它们的寿命，所以单独设字节上限，
/// 并在内存压力时随解码缓存一起清空（`MemoryPressureCoordinator`）。
enum RecentCoverImages {
    static let byteLimit = 8 * 1024 * 1024

    static let cache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 120
        cache.totalCostLimit = byteLimit
        return cache
    }()

    /// 同一个封面（书源 + 网址 / 本地路径）最近显示过的图，不带显示尺寸。
    /// 列表里 73×98 的封面点进详情页后要立刻以 124×172 等尺寸显示：首帧先复用这张图放大铺满，
    /// 后台仍按新尺寸重新解码替换，避免先闪回占位封面再淡入。
    static let reuseCache: NSCache<NSString, UIImage> = {
        let cache = NSCache<NSString, UIImage>()
        cache.countLimit = 120
        cache.totalCostLimit = byteLimit / 2
        return cache
    }()

    static func store(_ image: UIImage, forKey key: String, reuseKey: String? = nil) {
        let cost = cost(of: image)
        cache.setObject(image, forKey: key as NSString, cost: cost)
        if let reuseKey, !reuseKey.isEmpty {
            reuseCache.setObject(image, forKey: reuseKey as NSString, cost: cost)
        }
    }

    /// 先取这个封面位原尺寸的图；没有再看同一个封面在其他尺寸下最近显示过的图。
    static func recentImage(forKey key: String, reuseKey: String) -> UIImage? {
        if let exact = cache.object(forKey: key as NSString) { return exact }
        guard !reuseKey.isEmpty else { return nil }
        return reuseCache.object(forKey: reuseKey as NSString)
    }

    /// 位图实际占用：行字节 × 高；拿不到 CGImage 时按像素尺寸 × 4 估算。
    static func cost(of image: UIImage) -> Int {
        if let cgImage = image.cgImage { return cgImage.bytesPerRow * cgImage.height }
        let pixels = image.size.width * image.scale * image.size.height * image.scale
        return Int(pixels.isFinite ? pixels * 4 : 0)
    }

    static func removeAll() {
        cache.removeAllObjects()
        reuseCache.removeAllObjects()
    }

    static func key(sourceID: String, coverURL: String?, localPath: String?, width: CGFloat, height: CGFloat) -> String {
        remoteKey(sourceID: sourceID, coverURL: coverURL, width: width, height: height)
            + "|" + (localPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "")
    }

    /// 跨尺寸复用用的键：不含尺寸。
    /// 有远程地址时，本地路径只是这张远程图落的缓存文件（网络缓存），与详情页的 nil 路径是同封面；
    /// 自选封面和本地书文件才是另一张图，按路径区分。两者都没有时返回空串（不参与复用）。
    static func reuseKey(sourceID: String, coverURL: String?, localPath: String?) -> String {
        let url = coverURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let path = localPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if !url.isEmpty, path.isEmpty || (!isCustomCover(path) && localBookID(path) == nil) {
            return "remote|\(sourceID)|\(url)"
        }
        if url.isEmpty, path.isEmpty { return "" }
        return "local|\(sourceID)|\(url)|\(path)"
    }

    /// 不含本地路径的那部分：书源、网址、尺寸。
    static func remoteKey(sourceID: String, coverURL: String?, width: CGFloat, height: CGFloat) -> String {
        [
            sourceID,
            coverURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            "\(width)x\(height)"
        ].joined(separator: "|")
    }

    private static let localRoot = LocalBookFiles.root.path + "/"
    private static let customRoot = BookCustomCoverFiles.root.path + "/"

    private static func localBookID(_ path: String) -> Substring? {
        guard path.hasPrefix(localRoot) else { return nil }
        let parts = path.dropFirst(localRoot.count).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count >= 2, !parts.contains(where: { $0.isEmpty || $0 == "." || $0 == ".." }),
              let id = parts.first, LocalBook.isValidID(String(id)) else { return nil }
        return id
    }

    /// 只认两个写入器生成的路径。网络缓存和 EPUB 内的同名图片仍按原规则过滤。
    static func isCustomCover(_ path: String) -> Bool {
        guard path.hasSuffix(".jpg") else { return false }
        let stem: Substring
        if path.hasPrefix(customRoot) {
            stem = path.dropFirst(customRoot.count).dropLast(4)
        } else if let id = localBookID(path) {
            let prefix = localRoot + String(id) + "/custom-cover-"
            guard path.hasPrefix(prefix) else { return false }
            stem = path.dropFirst(prefix.count).dropLast(4)
        } else { return false }
        return stem.count == 36 && UUID(uuidString: String(stem)) != nil
    }

    /// 同一网址可能被多本书共用，不能把前一本的自选图暂借给下一本。
    static func keepsShownImage(
        previousKey: String?,
        sourceID: String,
        coverURL: String?,
        localPath: String? = nil,
        width: CGFloat,
        height: CGFloat
    ) -> Bool {
        let prefix = remoteKey(sourceID: sourceID, coverURL: coverURL, width: width, height: height) + "|"
        guard let previousKey, previousKey.hasPrefix(prefix) else { return false }
        let previousPath = String(previousKey.dropFirst(prefix.count))
        if let id = localBookID(previousPath) { return id == localBookID(localPath ?? "") }
        return coverURL?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
            && !previousPath.hasPrefix(customRoot) && localBookID(localPath ?? "") == nil
    }
}

/// 网络或磁盘取回的封面从占位淡入的统一节奏，在线书与本地书共用。
enum CoverImageFadeIn {
    static let minimumPlaceholderDuration: TimeInterval = 0.12

    /// 占位已经显示一会儿才值得淡入；经典主题和减弱动态效果下直接替换。
    static func apply(placeholderSince: TimeInterval?, update: () -> Void) {
        if AppSkinBehavior.active.coverFadeIn, !AppMotion.reduceMotionEnabled,
           let placeholderSince,
           ProcessInfo.processInfo.systemUptime - placeholderSince >= minimumPlaceholderDuration {
            withAnimation(.easeOut(duration: 0.28), update)
        } else {
            update()
        }
    }
}

struct DecodedCoverImageView<Placeholder: View>: View {
    let sourceID: String
    let coverURL: String?
    let localPath: String?
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat
    /// 铺开的封面不画书脊（夜阑详情页的封面是整幅铺满的，不是立在纸上的一本书）。
    var showsSpine: Bool = true
    let placeholder: () -> Placeholder

    @Environment(\.coverImageDependencies) private var coverDependencies
    @Environment(\.displayScale) private var displayScale
    @State private var loadedImage: UIImage?
    /// `loadedImage` 属于哪个封面位（`recentKey`）：换了封面才清空，同一封面重新加载时不先闪回占位。
    @State private var shownKey: String?
    @State private var loadID = UUID()
    /// 占位已经在屏幕上停留过一会儿：此后到的封面才值得淡入，首帧就有的直接显示。
    @State private var placeholderSince: TimeInterval?

    init(
        sourceID: String,
        coverURL: String?,
        localPath: String? = nil,
        width: CGFloat,
        height: CGFloat,
        cornerRadius: CGFloat,
        showsSpine: Bool = true,
        @ViewBuilder placeholder: @escaping () -> Placeholder
    ) {
        self.sourceID = sourceID
        self.coverURL = coverURL
        self.localPath = localPath
        self.width = width
        self.height = height
        self.cornerRadius = cornerRadius
        self.showsSpine = showsSpine
        self.placeholder = placeholder
        // 从阅读器返回时详情页/发现页的视图会重建，@State 清空，首帧先画占位再异步取图，
        // 看起来像「刷新」了一下。这个封面位最近显示过的图首帧直接用，后台照常再取一次。
        // 列表（73×98）进详情页（尺寸不同）时原尺寸查不到，复用同一个封面最近显示过的图。
        let key = Self.recentKey(sourceID: sourceID, coverURL: coverURL, localPath: localPath, width: width, height: height)
        if let recent = Self.recentImage(forKey: key, reuseKey: Self.reuseKey(sourceID: sourceID, coverURL: coverURL, localPath: localPath)) {
            _loadedImage = State(initialValue: recent)
            _shownKey = State(initialValue: key)
        }
    }

    private static func recentKey(sourceID: String, coverURL: String?, localPath: String?, width: CGFloat, height: CGFloat) -> String {
        RecentCoverImages.key(sourceID: sourceID, coverURL: coverURL, localPath: localPath, width: width, height: height)
    }

    private static func reuseKey(sourceID: String, coverURL: String?, localPath: String?) -> String {
        RecentCoverImages.reuseKey(sourceID: sourceID, coverURL: coverURL, localPath: localPath)
    }

    private static func recentImage(forKey key: String, reuseKey: String) -> UIImage? {
        RecentCoverImages.recentImage(forKey: key, reuseKey: reuseKey)
    }

    private var recentKey: String {
        Self.recentKey(sourceID: sourceID, coverURL: coverURL, localPath: localPath, width: width, height: height)
    }

    private var reuseKey: String {
        Self.reuseKey(sourceID: sourceID, coverURL: coverURL, localPath: localPath)
    }

    private var canKeepDisplayedImage: Bool {
        shownKey == recentKey || RecentCoverImages.keepsShownImage(
            previousKey: shownKey, sourceID: sourceID, coverURL: coverURL, localPath: localPath,
            width: width, height: height
        )
    }

    var body: some View {
        Group {
            // SwiftUI 复用视图时，首帧早于 .task 执行，不能短暂显示另一本书的封面。
            if let loadedImage = canKeepDisplayedImage ? loadedImage : Self.recentImage(forKey: recentKey, reuseKey: reuseKey) {
                if AppBookCoverAppearanceKind.active.usesInkCover && showsSpine {
                    // 新版：真封面也有一道书脊，和占位封面同一种「立在纸上的书」质感；加载完淡入。
                    Image(uiImage: loadedImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: width, height: height)
                        .overlay(InkBookSpine(coverWidth: width))
                        .transition(.opacity)
                } else {
                    Image(uiImage: loadedImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: width, height: height)
                }
            } else {
                placeholder()
            }
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .task(id: taskKey) { await loadImage() }
    }

    private var taskKey: String {
        [
            sourceID,
            coverURL?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            localPath?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            "\(width)x\(height)@\(displayScale)"
        ].joined(separator: "|")
    }

    @MainActor
    private func loadImage() async {
        let currentID = UUID()
        loadID = currentID
        // 同一封面位重新加载时保留正在显示的图（有变化时下面会换掉）；换了封面才清空，回到占位。
        if shownKey != recentKey {
            let recent = Self.recentImage(forKey: recentKey, reuseKey: reuseKey)
            if recent != nil || !canKeepDisplayedImage {
                loadedImage = recent
                shownKey = recent == nil ? nil : recentKey
            }
        }
        placeholderSince = loadedImage == nil ? ProcessInfo.processInfo.systemUptime : nil
        // 暂留图只有解码成功才能替换。失败时清掉旧图，取消的请求不得清掉后继请求的结果。
        defer {
            if !Task.isCancelled, loadID == currentID, shownKey != recentKey {
                loadedImage = nil
                shownKey = nil
            }
        }

        let rawCoverURL = coverURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        let validRawURL = rawCoverURL?.isEmpty == false ? rawCoverURL : nil
        if let local = await imageFromLocalPath(localPath) {
            commit(local, loadID: currentID)
            return
        }
        guard !Task.isCancelled else { return }
        // Fast path: already cached under the plain URL (no source lookup needed).
        guard let coverDependencies else { return }
        if let raw = validRawURL,
           RemoteCoverPipeline.dataFromDataURL(raw) == nil,
           let cachedPath = await coverDependencies.coverStore.cachedPath(forRemoteURL: CoverRequestReference.strippedURL(raw)) {
            if let cached = await decodedImage(contentsOfFile: cachedPath) {
                commit(cached, loadID: currentID)
                return
            }
            // 缓存文件解码失败（坏图/占位图）：删坏文件 + 负缓存，
            // 不让同一坏文件每次出现都反复解码；下方管线在负缓存期直接落空。
            await coverDependencies.coverStore.discardUndecodableCover(atPath: cachedPath)
        }

        guard let rawURL = validRawURL,
              let legadoImageDecoder = coverDependencies.legadoImageDecoder() else {
            return
        }
        guard let payload = await RemoteCoverPipeline.resolveCoverPayload(
            sourceID: sourceID,
            rawCoverURL: rawURL,
            sourceRepository: coverDependencies.sourceRepository,
            coverStore: coverDependencies.coverStore,
            legadoImageDecoder: legadoImageDecoder
        ) else {
            return
        }
        switch payload {
        case .data(let imageData, let cacheSalt):
            if let image = await DisplayImageDecoder.shared.image(
                data: imageData,
                identity: sourceID + "|" + (cacheSalt ?? ""),
                size: CGSize(width: width, height: height),
                scale: displayScale,
                rejectsPlaceholder: true
            ) {
                commit(image, loadID: currentID)
            }
        case .cachedFile(let cachedPath, let cacheSalt):
            if let image = await decodedImage(contentsOfFile: cachedPath, cacheSalt: cacheSalt) {
                commit(image, loadID: currentID)
            } else if !Task.isCancelled {
                await coverDependencies.coverStore.discardUndecodableCover(atPath: cachedPath)
            }
        }
    }

    @MainActor
    private func commit(_ image: UIImage, loadID: UUID) {
        guard !Task.isCancelled, self.loadID == loadID else { return }
        RecentCoverImages.store(image, forKey: recentKey, reuseKey: reuseKey)
        shownKey = recentKey
        // 新版：网络/磁盘取回的封面从占位淡入；内存里已有的（首帧前就拿到）不做动画。经典原样替换。
        if loadedImage == nil {
            CoverImageFadeIn.apply(placeholderSince: placeholderSince) { loadedImage = image }
        } else {
            loadedImage = image
        }
    }

    private func imageFromLocalPath(_ path: String?) async -> UIImage? {
        guard let path = path?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty else {
            return nil
        }
        return await decodedImage(contentsOfFile: path, rejectsPlaceholder: !RecentCoverImages.isCustomCover(path))
    }

    private func decodedImage(contentsOfFile path: String, cacheSalt: String? = nil, rejectsPlaceholder: Bool = true) async -> UIImage? {
        await DisplayImageDecoder.shared.image(
            contentsOfFile: path,
            identity: sourceID + "|" + (cacheSalt ?? ""),
            size: CGSize(width: width, height: height),
            scale: displayScale,
            rejectsPlaceholder: rejectsPlaceholder
        )
    }
}
#else
struct DecodedCoverImageView<Placeholder: View>: View {
    let sourceID: String
    let coverURL: String?
    let localPath: String?
    let width: CGFloat
    let height: CGFloat
    let cornerRadius: CGFloat
    var showsSpine: Bool = true
    let placeholder: () -> Placeholder

    var body: some View {
        placeholder()
            .frame(width: width, height: height)
            .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}
#endif
