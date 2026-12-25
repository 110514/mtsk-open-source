//
//  DiscoverSourceLoginButton.swift
//  mtsk
//

import SwiftUI

/// 发现页顶栏的书源登录入口：把 `hasLoginEntry` 探测从 SwiftUI `body` 同步求值移到
/// 异步 `.task(id:)`，避免顶栏因搜索/页面状态重算时在主线程阻塞到 Cookie/JS 锁。
struct DiscoverSourceLoginButton<Label: View, Trailing: View>: View {
    let source: StoredSource?
    let container: DependencyContainer
    @ObservedObject var viewModel: DiscoverViewModel
    let authCoordinator: SourceAuthenticationCoordinator
    @ViewBuilder let label: (StoredSource) -> Label
    @ViewBuilder let trailing: () -> Trailing

    @State private var resolvedIdentity: String?
    @State private var showsLoginEntry = false

    var body: some View {
        HStack(spacing: 0) {
            // 首次探测前没有按钮。保留稳定的宿主，让 task 能在这时启动。
            Color.clear.frame(width: 0, height: 0).accessibilityHidden(true).allowsHitTesting(false)
            if let source,
               resolvedIdentity == probeIdentity,
               showsLoginEntry {
                Button {
                    DiscoverSourceLogin.open(source, viewModel: viewModel, authCoordinator: authCoordinator)
                } label: {
                    label(source)
                }
                .buttonStyle(AppPressableButtonStyle())
                .accessibilityLabel("书源登录")
                .accessibilityIdentifier("root.discover.login.button")
                trailing()
            }
        }
        .task(id: probeIdentity) {
            guard let source else {
                resolvedIdentity = nil
                showsLoginEntry = false
                return
            }
            let targetIdentity = probeIdentity
            let service = container.legadoAccessActionService
            let hasEntry = await Task.detached(priority: .userInitiated) {
                DiscoverSourceLogin.hasLoginEntry(for: source, accessActionService: service)
            }.value
            guard !Task.isCancelled else { return }
            resolvedIdentity = targetIdentity
            showsLoginEntry = hasEntry
        }
    }

    private var probeIdentity: String {
        guard let source else { return "" }
        return "\(source.alias)|\(source.updatedAt.timeIntervalSince1970)|\(source.source.loginUrl ?? "")"
    }
}
