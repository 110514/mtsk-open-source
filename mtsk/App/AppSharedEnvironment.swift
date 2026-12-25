//
//  AppSharedEnvironment.swift
//  mtsk
//

import SwiftUI

@MainActor
extension DependencyContainer {
    var coverImageDependencies: CoverImageDependencies {
        CoverImageDependencies(
            coverStore: coverStore,
            sourceRepository: sourceRepository,
            legadoImageDecoder: { [weak self] in self?.legadoImageDecoder }
        )
    }

    var sourceAuthRecoveryDependencies: SourceAuthRecoveryDependencies {
        SourceAuthRecoveryDependencies(
            sourceRepository: sourceRepository,
            legadoAccessActionService: legadoAccessActionService,
            sourceAuthCoordinator: sourceAuthCoordinator
        )
    }

    var sourceSwitchAuthDependencies: SourceSwitchAuthDependencies {
        SourceSwitchAuthDependencies(
            sourceRepository: sourceRepository,
            legadoAccessActionService: legadoAccessActionService,
            sourceScriptToastCenter: sourceScriptToastCenter,
            sourceLoginRejections: sourceLoginRejections,
            invalidateXBSResponseCache: { [weak self] sources in
                self?.invalidateXBSResponseCache(for: sources)
            }
        )
    }
}

extension View {
    /// 向根视图及独立弹窗/UIHostingController 子树统一注入应用容器与共享控件所需的窄环境依赖。
    @MainActor
    func appContainerEnvironment(_ container: DependencyContainer) -> some View {
        environmentObject(container)
            .environment(\.coverImageDependencies, container.coverImageDependencies)
            .environment(\.catalogCacheRepository, container.cacheRepository)
    }
}
