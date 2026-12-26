//
//  CoverStore.swift
//  mtsk
//
//  Created by Codex on 2026/3/26.
//

import CryptoKit
import Foundation

actor CoverStore {
    typealias DataTransformer = (Data) async -> Data?

    private let fileManager: FileManager
    private let directoryURL: URL
    private let session: URLSession
    private enum DownloadOutcome {
        case stored(String)
        /// HTTP 4xx/5xx or a non-image body: retrying soon will not help.
        case permanentFailure
        /// Timeout, offline or connection reset: worth retrying shortly.
        case transientFailure
    }

    private var inFlightDownloads: [String: Task<DownloadOutcome, Never>] = [:]
    private var failedDownloadTimes: [String: (at: Date, ttl: TimeInterval)] = [:]
    private let permanentFailureTTL: TimeInterval = 600
    private let transientFailureTTL: TimeInterval = 20
    private let requestTimeout: TimeInterval = 20

    init(fileManager: FileManager = .default, directoryURL: URL? = nil, session: URLSession = .shared) {
        self.fileManager = fileManager
        self.session = session
        let coverDirectory: URL
        if let directoryURL {
            coverDirectory = directoryURL
        } else {
            let base = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSTemporaryDirectory())
            let root = base.appendingPathComponent("mtsk", isDirectory: true)
            coverDirectory = root.appendingPathComponent("cover-cache", isDirectory: true)
        }
        try? fileManager.createDirectory(at: coverDirectory, withIntermediateDirectories: true)
        self.directoryURL = coverDirectory
    }

    func cachedPath(forRemoteURL remoteURLString: String?, cacheKeySalt: String? = nil) -> String? {
        guard let remoteURLString = normalizedRemoteURLString(remoteURLString) else { return nil }
        let localURL = localFileURL(forRemoteURLString: remoteURLString, cacheKeySalt: cacheKeySalt)
        guard fileManager.fileExists(atPath: localURL.path) else {
            return nil
        }
        return localURL.path
    }

    func cacheCoverIfNeeded(
        remoteURLString: String?,
        cacheKeySalt: String? = nil,
        requestHeaders: [String: String] = [:],
        dataTransformer: DataTransformer? = nil
    ) async -> String? {
        guard let remoteURLString = normalizedRemoteURLString(remoteURLString) else { return nil }
        if let existing = cachedPath(forRemoteURL: remoteURLString, cacheKeySalt: cacheKeySalt) {
            return existing
        }
        guard let remoteURL = URL(string: remoteURLString) else { return nil }
        let requestKey = coverRequestKey(remoteURLString: remoteURLString, cacheKeySalt: cacheKeySalt)
        guard !isRecentlyFailed(requestKey) else {
            return nil
        }
        if let inFlight = inFlightDownloads[requestKey] {
            if case .stored(let path) = await inFlight.value { return path }
            return nil
        }

        let task = Task { [remoteURL, remoteURLString, cacheKeySalt, requestHeaders, dataTransformer] in
            await self.downloadAndCacheCover(
                remoteURL: remoteURL,
                remoteURLString: remoteURLString,
                cacheKeySalt: cacheKeySalt,
                requestHeaders: requestHeaders,
                dataTransformer: dataTransformer
            )
        }
        inFlightDownloads[requestKey] = task
        let outcome = await task.value
        inFlightDownloads[requestKey] = nil
        switch outcome {
        case .stored(let path):
            failedDownloadTimes[requestKey] = nil
            return path
        case .permanentFailure:
            failedDownloadTimes[requestKey] = (Date(), permanentFailureTTL)
            return nil
        case .transientFailure:
            failedDownloadTimes[requestKey] = (Date(), transientFailureTTL)
            return nil
        }
    }

    private func downloadAndCacheCover(
        remoteURL: URL,
        remoteURLString: String,
        cacheKeySalt: String?,
        requestHeaders: [String: String],
        dataTransformer: DataTransformer?
    ) async -> DownloadOutcome {
        var request = URLRequest(url: remoteURL)
        request.timeoutInterval = requestTimeout
        for (key, value) in requestHeaders {
            request.setValue(value, forHTTPHeaderField: key)
        }
        do {
            let (data, response) = try await session.data(for: request)
            guard !data.isEmpty else { return .permanentFailure }

            if let http = response as? HTTPURLResponse,
               !(200 ... 299).contains(http.statusCode) {
                // 5xx 多为站点瞬时抖动，短时间后值得再试；4xx 通常是防盗链/不存在。
                return http.statusCode >= 500 ? .transientFailure : .permanentFailure
            }

            let imageData: Data
            if let dataTransformer {
                guard let transformed = await dataTransformer(data), !transformed.isEmpty else {
                    return .permanentFailure
                }
                imageData = transformed
            } else {
                // 部分图片 CDN（例如拷贝漫画的 s*.mangafunb.fun 节点）把 JPEG/PNG 以
                // `binary/octet-stream` 下发，Content-Type 不可信：不是 image/* 时用文件头
                // 确认确实是图片，避免把 HTML 错误页写进封面缓存，同时不再误杀这类封面。
                if let mimeType = response.mimeType?.lowercased(),
                   !mimeType.hasPrefix("image/"),
                   !Self.looksLikeImageData(data) {
                    return .permanentFailure
                }
                imageData = data
            }

            let localURL = localFileURL(
                forRemoteURLString: remoteURLString,
                cacheKeySalt: cacheKeySalt
            )
            try imageData.write(to: localURL, options: [.atomic])
            return .stored(localURL.path)
        } catch {
            return .transientFailure
        }
    }

    /// 按文件头判断字节是否像图片（JPEG / PNG / GIF / WebP / BMP / TIFF / HEIC·AVIF 等 `ftyp` 容器）。
    /// 只用于 Content-Type 不是 `image/*` 时兜底放行，最终仍由图片解码器校验。
    static func looksLikeImageData(_ data: Data) -> Bool {
        let bytes = [UInt8](data.prefix(16))
        guard bytes.count >= 4 else { return false }
        if bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF { return true } // JPEG
        if bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47 { return true } // PNG
        if bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38 { return true } // GIF
        if bytes[0] == 0x42, bytes[1] == 0x4D { return true } // BMP
        if bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
           bytes.count >= 12,
           bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 { return true } // WebP
        if bytes[0] == 0x49, bytes[1] == 0x49, bytes[2] == 0x2A, bytes[3] == 0x00 { return true } // TIFF LE
        if bytes[0] == 0x4D, bytes[1] == 0x4D, bytes[2] == 0x00, bytes[3] == 0x2A { return true } // TIFF BE
        if bytes.count >= 12,
           bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 { return true } // HEIC / AVIF
        return false
    }

    private func coverRequestKey(remoteURLString: String, cacheKeySalt: String?) -> String {
        [remoteURLString, cacheKeySalt ?? ""].joined(separator: "|")
    }

    private func isRecentlyFailed(_ requestKey: String, now: Date = Date()) -> Bool {
        guard let failure = failedDownloadTimes[requestKey] else {
            return false
        }
        guard now.timeIntervalSince(failure.at) < failure.ttl else {
            failedDownloadTimes[requestKey] = nil
            return false
        }
        return true
    }

    func cacheFileCount() -> Int {
        (try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ).count) ?? 0
    }

    func cacheSizeInBytes() -> Int64 {
        let urls = (try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []
        return urls.reduce(into: Int64(0)) { partial, url in
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            partial += Int64(values?.fileSize ?? 0)
        }
    }

    func clearCache() throws {
        let urls = try fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        )
        for url in urls {
            try? fileManager.removeItem(at: url)
        }
    }

    private func normalizedRemoteURLString(_ raw: String?) -> String? {
        guard let raw = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        guard let url = URL(string: raw), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return raw
    }

    private func localFileURL(forRemoteURLString remoteURLString: String, cacheKeySalt: String?) -> URL {
        let cacheKey = [remoteURLString, cacheKeySalt ?? ""].joined(separator: "|")
        let digest = SHA256.hash(data: Data(cacheKey.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let safeExtension = safeExtension(remoteURLString: remoteURLString)
        return directoryURL.appendingPathComponent("\(hex).\(safeExtension)")
    }

    private func safeExtension(remoteURLString: String) -> String {
        if let ext = URL(string: remoteURLString)?.pathExtension.lowercased(),
           ["jpg", "jpeg", "png", "webp", "gif", "bmp"].contains(ext) {
            return ext
        }
        return "img"
    }
}
