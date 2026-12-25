//
//  SourceAuthenticationHost.swift
//  mtsk
//
//  主书源工作流（Reader / Search / SourceDetail）的唯一登录/验证呈现入口
//  （挂在 RootView）。RSS 订阅页保留自有登录页（独立生命周期，暂不纳入）。
//  产品页只向 SourceAuthenticationCoordinator 发 request，不拥有 .sheet；
//  恢复执行也在这里统一触发，凭一次性、带身份的令牌。
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct SourceAuthenticationHost: View {
    @ObservedObject var coordinator: SourceAuthenticationCoordinator
    let service: LegadoAccessActionService
    var toastCenter: SourceScriptToastCenter? = nil
    var loginRejections: SourceLoginRejectionStore? = nil
    var sourceRepository: SQLiteSourceRepository? = nil
    var onInvalidateSourceCache: (([StoredSource]) -> Void)? = nil
    var onFailedLoginFormWrite: ((SourceFailedLoginFormTransition) -> Void)? = nil

    var body: some View {
        Color.clear
            .frame(width: 0, height: 0)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .sheet(item: coordinator.bindingForSheet()) { payload in
                LegadoSourceLoginSheet(
                    payload: payload,
                    service: service,
                    coordinator: coordinator,
                    toastCenter: toastCenter,
                    loginRejections: loginRejections,
                    sourceRepository: sourceRepository,
                    onInvalidateSourceCache: onInvalidateSourceCache,
                    onFailedLoginFormWrite: onFailedLoginFormWrite,
                    onAuthenticated: {
                        // 同步消费先于 dismiss：dismiss 随时关闭页面，
                        // 但 work 已经拿到，不受影响。
                        guard let resumed = coordinator.completeAuthentication(requestID: payload.requestID) else { return }
                        Task { await runResume(resumed) }
                    }
                )
                .background {
                    #if canImport(UIKit)
                    SourceLoginSheetLifetimeObserver {
                        // 兜底处理宿主被移除：按钮和下滑已主动取消事务。
                        // 全屏书源浏览器的 onDisappear 不算关闭。
                        coordinator.cancel(requestID: payload.requestID)
                    }
                    .id(payload.requestID)
                    .frame(width: 0, height: 0)
                    #endif
                }
            }
            .alert(item: $coordinator.resumeFailure) { failure in
                Alert(
                    title: Text("登录后恢复失败"),
                    message: Text(failure.message),
                    dismissButton: .default(Text("知道了"))
                )
            }
    }

    @MainActor
    private func runResume(_ resumed: (token: SourceAuthResumeToken, action: AuthResumeAction)) async {
        guard coordinator.notifyResuming(token: resumed.token) else { return }
        // iOS 16.0–16.3 TaskLocal.withValue 崩溃（详见 SourcePipelineAdmission.withPermit 注释）。
        // 老系统跳过 bypassRead 标记：登录恢复走默认缓存策略，功能降级不崩。
        let runResumeAction: () async -> AuthResumeOutcome = {
            await resumed.action.run(resumed.token)
        }
        let outcome: AuthResumeOutcome
        if #available(iOS 17.0, *) {
            outcome = await XBSRequestCacheContext.$bypassRead.withValue(true) {
                await runResumeAction()
            }
        } else {
            outcome = await runResumeAction()
        }
        coordinator.notifyResumeCompleted(
            token: resumed.token,
            outcome: outcome,
            failureMessage: resumed.action.failureMessage
        )
    }
}

extension SourceAuthenticationCoordinator {
    /// SwiftUI 写回 nil 时立即取消对应事务，避免 pending 仍非空而重新呈现。
    /// 捕获本次绑定的身份，不能在 setter 内读取当前 pending 的 ID：
    /// A→B 交接时旧 A 的关闭回调不得取消 B。网页覆盖不写回 nil。
    func bindingForSheet() -> Binding<SourceLoginSheetPayload?> {
        let requestID = pending?.id
        return Binding(
            get: { [weak self] in
                guard let pending = self?.pending, pending.id == requestID else { return nil }
                return SourceLoginSheetPayload(source: pending.source, requestID: pending.id)
            },
            set: { [weak self] payload in
                guard payload == nil, let requestID else { return }
                self?.cancel(requestID: requestID)
            }
        )
    }
}

#if canImport(UIKit)
private struct SourceLoginSheetLifetimeObserver: UIViewRepresentable {
    let onRemoved: () -> Void

    final class Coordinator {
        let onRemoved: () -> Void
        init(onRemoved: @escaping () -> Void) { self.onRemoved = onRemoved }
    }

    func makeCoordinator() -> Coordinator { Coordinator(onRemoved: onRemoved) }

    func makeUIView(context: Context) -> UIView {
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {}

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        // SwiftUI 销毁时的状态更新放到下一轮主线程，避免在视图更新中发布。
        DispatchQueue.main.async { coordinator.onRemoved() }
    }
}
#endif

struct SourceAuthRecoveryDependencies {
    let sourceRepository: SQLiteSourceRepository
    let legadoAccessActionService: LegadoAccessActionService
    let sourceAuthCoordinator: SourceAuthenticationCoordinator
}

/// 为详情页、视频、漫画、有声书等业务页提供统一的「登录后恢复」派发入口，避免各视图重复查询书源与鉴权协调器样板代码。
@MainActor
enum SourceAuthRecoveryLauncher {
    static func requestLoginAndResume(
        sourceID: String,
        reason: String,
        kind: AuthResumeKind,
        bookID: String? = nil,
        chapterID: String? = nil,
        dependencies: SourceAuthRecoveryDependencies,
        onUnavailable: ((String) -> Void)? = nil,
        resume: @escaping @MainActor () async -> Bool
    ) {
        requestLoginAndResumeOutcome(
            sourceID: sourceID,
            reason: reason,
            kind: kind,
            bookID: bookID,
            chapterID: chapterID,
            dependencies: dependencies,
            onUnavailable: onUnavailable,
            resume: { await resume() ? .resumed : .failed }
        )
    }

    static func requestLoginAndResumeOutcome(
        sourceID: String,
        reason: String,
        kind: AuthResumeKind,
        bookID: String? = nil,
        chapterID: String? = nil,
        dependencies: SourceAuthRecoveryDependencies,
        onUnavailable: ((String) -> Void)? = nil,
        resume: @escaping @MainActor () async -> AuthResumeOutcome
    ) {
        let trimmedID = sourceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedID.isEmpty else {
            onUnavailable?("未找到对应的书源，请前往「书源管理」手动登录。")
            return
        }
        Task { @MainActor in
            var stored = try? await dependencies.sourceRepository.fetchSource(alias: trimmedID)
            if stored == nil {
                stored = try? await dependencies.sourceRepository.fetchSource(bookSourceUrl: trimmedID)
            }
            guard let stored else {
                onUnavailable?("未找到该书源（\(trimmedID)），可能已被删除。")
                return
            }
            let authSource = LegadoExecutionSourceFactory.makeForAuthentication(from: stored)
            guard dependencies.legadoAccessActionService.hasLoginEntry(for: authSource) || LegadoAccessActionService.manualSiteLoginRequest(for: authSource) != nil else {
                onUnavailable?("该书源未配置登录入口，请检查书源设置或更换书源。")
                return
            }
            dependencies.sourceAuthCoordinator.requestLoginAndResume(
                source: stored,
                reason: reason,
                intent: AuthResumeIntent(
                    context: AuthResumeContext(bookID: bookID, chapterID: chapterID),
                    action: AuthResumeAction(kind: kind) { _ in
                        await resume()
                    }
                )
            )
        }
    }
}
