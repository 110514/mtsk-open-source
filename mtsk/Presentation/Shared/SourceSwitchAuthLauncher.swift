import Foundation
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct SourceSwitchAuthDependencies {
    let sourceRepository: SQLiteSourceRepository
    let legadoAccessActionService: LegadoAccessActionService
    let sourceScriptToastCenter: SourceScriptToastCenter
    let sourceLoginRejections: SourceLoginRejectionStore
    let invalidateXBSResponseCache: ([StoredSource]) -> Void
}

/// 换源页（正文阅读器 / 漫画阅读器 / 书籍详情 / 目录页）共用的长按「登录 / 打开原网页（过 CF 盾）」启动器。
/// 统一从当前窗口最顶层 UIViewController 呈现，避免在 .sheet 换源页内部弹出时被父级模态视图拦截。
@MainActor
enum SourceSwitchAuthLauncher {
    static func openLogin(
        sourceID: String,
        preferredURL: String? = nil,
        dependencies: SourceSwitchAuthDependencies,
        onMessage: ((String) -> Void)? = nil,
        onCompleted: @escaping @MainActor () async -> Void
    ) {
        Task { @MainActor in
            guard let stored = await resolveSource(sourceID: sourceID, sourceRepository: dependencies.sourceRepository) else {
                onMessage?("未找到该书源，可能已被删除")
                return
            }
            let authSource = LegadoExecutionSourceFactory.makeForAuthentication(from: stored)
            let hasLogin = dependencies.legadoAccessActionService.hasLoginEntry(for: authSource)
                || LegadoAccessActionService.manualSiteLoginRequest(for: authSource) != nil
            guard hasLogin else {
                // 未单独配置登录入口时，直接打开书源原网页供用户过 CF 盾或手动登录。
                openOriginWebPage(
                    sourceID: stored.alias,
                    preferredURL: preferredURL,
                    dependencies: dependencies,
                    onMessage: onMessage,
                    onCompleted: onCompleted
                )
                return
            }
            #if canImport(UIKit)
            guard let presenter = topMostViewController() else {
                onMessage?("当前无法打开登录页面，请稍后重试")
                return
            }
            let payload = SourceLoginSheetPayload(source: stored, requestID: UUID())
            let sheet = LegadoSourceLoginSheet(
                payload: payload,
                service: dependencies.legadoAccessActionService,
                coordinator: nil,
                toastCenter: dependencies.sourceScriptToastCenter,
                loginRejections: dependencies.sourceLoginRejections,
                sourceRepository: dependencies.sourceRepository,
                onInvalidateSourceCache: { sources in
                    dependencies.invalidateXBSResponseCache(sources)
                },
                onAuthenticated: {
                    Task { @MainActor in
                        dependencies.sourceLoginRejections.clear(alias: stored.alias)
                        dependencies.invalidateXBSResponseCache([stored])
                        await onCompleted()
                    }
                }
            )
            let hosting = UIHostingController(rootView: sheet)
            hosting.modalPresentationStyle = .pageSheet
            presenter.present(hosting, animated: true)
            #else
            onMessage?("当前平台不支持打开登录页面")
            #endif
        }
    }

    static func openOriginWebPage(
        sourceID: String,
        preferredURL: String? = nil,
        dependencies: SourceSwitchAuthDependencies,
        onMessage: ((String) -> Void)? = nil,
        onDisableSource: (@MainActor () async throws -> Void)? = nil,
        onCompleted: @escaping @MainActor () async -> Void
    ) {
        Task { @MainActor in
            guard let stored = await resolveSource(sourceID: sourceID, sourceRepository: dependencies.sourceRepository) else {
                onMessage?("未找到该书源，可能已被删除")
                return
            }
            guard let targetURL = originWebURL(for: stored, preferredURL: preferredURL) else {
                onMessage?("该书源没有可打开的原网页地址")
                return
            }
            #if canImport(UIKit) && canImport(WebKit)
            guard let presenter = topMostViewController() else {
                onMessage?("当前无法打开内置网页，请稍后重试")
                return
            }
            let sourceKey = stored.cookiePartitionKey
            let sourceName = stored.normalized.sourceName
            if !sourceKey.isEmpty {
                SourceVerificationHelp.shared.clearResult(sourceKey: sourceKey)
            }
            let browser = SourceBrowserViewController(
                url: targetURL,
                title: sourceName.isEmpty ? targetURL : sourceName,
                sourceKey: sourceKey.isEmpty ? nil : sourceKey,
                sourceName: sourceName,
                verificationEnable: true,
                refetchAfterSuccess: false,
                httpHandler: { rawURL in
                    SourceBrowserHTTPResult(body: "", headers: [:], statusCode: nil, finalURL: rawURL)
                },
                completion: { _, action in
                    Task { @MainActor in
                        switch action {
                        case .disableSource:
                            do {
                                if let onDisableSource {
                                    try await onDisableSource()
                                } else {
                                    try await dependencies.sourceRepository.disableSourceByID(stored.alias)
                                }
                                onMessage?("已禁用 \(sourceName)")
                            } catch {
                                onMessage?("禁用失败：\(error.localizedDescription)")
                            }
                        case .deleteSource:
                            do {
                                try await dependencies.sourceRepository.deleteSourceByID(stored.alias)
                                dependencies.invalidateXBSResponseCache([stored])
                                onMessage?("已删除 \(sourceName)")
                                await onCompleted()
                            } catch {
                                onMessage?("删除失败：\(error.localizedDescription)")
                            }
                        case .confirm, .cancel:
                            // SourceBrowserViewController 在 confirm 和 cancel 时都会同步 WKWebView Cookie 到 sourceKey 分区。
                            dependencies.sourceLoginRejections.clear(alias: stored.alias)
                            dependencies.invalidateXBSResponseCache([stored])
                            await onCompleted()
                        }
                    }
                }
            )
            browser.present(from: presenter)
            #else
            onMessage?("当前平台不支持打开内置网页")
            #endif
        }
    }

    private static func resolveSource(sourceID: String, sourceRepository: SQLiteSourceRepository) async -> StoredSource? {
        guard !sourceID.isEmpty else { return nil }
        return try? await sourceRepository.fetchSourceByID(sourceID)
    }

    nonisolated static func canOpenOriginWebPage(sourceURL: String?, preferredURL: String? = nil) -> Bool {
        if normalizedHTTPURL(preferredURL) != nil {
            return true
        }
        if let sourceURL,
           let root = LegadoAccessActionService.siteRootURL(for: sourceURL)?.absoluteString,
           normalizedHTTPURL(root) != nil {
            return true
        }
        return normalizedHTTPURL(sourceURL) != nil
    }

    nonisolated static func originWebURL(for stored: StoredSource, preferredURL: String?) -> String? {
        if let preferred = normalizedHTTPURL(preferredURL) {
            return preferred
        }
        if let root = LegadoAccessActionService.siteRootURL(for: stored.source.sourceUrl)?.absoluteString,
           let validRoot = normalizedHTTPURL(root) {
            return validRoot
        }
        if let direct = normalizedHTTPURL(stored.source.sourceUrl) {
            return direct
        }
        if let login = normalizedHTTPURL(stored.source.loginUrl) {
            return login
        }
        return nil
    }

    nonisolated static func normalizedHTTPURL(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines),
              !trimmed.isEmpty,
              let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            return nil
        }
        return trimmed
    }

    #if canImport(UIKit)
    private static func topMostViewController() -> UIViewController? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        let activeScene = scenes.first { $0.activationState == .foregroundActive } ?? scenes.first
        let keyWindow = activeScene?.windows.first { $0.isKeyWindow } ?? activeScene?.windows.first
        var current = keyWindow?.rootViewController
        while let presented = current?.presentedViewController {
            current = presented
        }
        return current
    }
    #endif
}
