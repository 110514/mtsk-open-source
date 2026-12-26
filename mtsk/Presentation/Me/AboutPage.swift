import SwiftUI
import UIKit

private let redJianDisclaimerText = """
红笺墨语提醒您：在使用红笺墨语前，请您务必仔细阅读并充分理解本声明内容。您可以选择不使用红笺墨语，但如果您使用红笺墨语，您的使用行为表示您知悉、理解并同意接受本声明的全部内容。

红笺墨语是一款可编程的网络浏览器（Web Browser），可通过编程浏览网络内容，包括但不限于文字、图片、音频和视频等。红笺墨语本身不提供任何数字内容，也不会对网络内容自动转码阅读，亦不会在服务器端保存任何数据。

您可以通过本地导入或通过访问网络的方式来使用红笺墨语。红笺墨语对其概不负责，亦不承担任何法律责任。任何通过使用红笺墨语而链接到第三方网页将视为附件或提供，您可能从这些网页中获取相关信息或服务，红笺墨语对其合法性概不负责，亦不承担任何责任。
"""

struct AboutPage: View {
    @Environment(\.openURL) private var openURL
    @EnvironmentObject private var container: DependencyContainer
    @State private var isDisclaimerPresented = false
    @State private var diagnosticPreview: AppLogger.DiagnosticExportPreview?
    @State private var pendingDiagnosticShareURL: URL?
    @State private var pendingDiagnosticError: String?
    @State private var shareErrorMessage: String?
    @StateObject private var sharePresenter = SystemSharePresenter()
    @State private var diagnosticExcludedCategories: Set<LogCategory> = []
    @State private var diagnosticExcludingSensitive = false
    @State private var isBuildingPreview = false
    @State private var isResetRuntimeLogsConfirmPresented = false
    @State private var isResettingRuntimeLogs = false
    @State private var isXProfileActionPresented = false
    @State private var didCopyXProfileLink = false

    private var isLogOperationBusy: Bool {
        isBuildingPreview || isResettingRuntimeLogs || sharePresenter.isBusy
            || diagnosticPreview != nil || pendingDiagnosticShareURL != nil
    }

    private let contactGroupURL = URL(string: "https://qm.qq.com/q/hnQ9sXO6Uo")!
    private let developerGroupURL = URL(string: "https://qm.qq.com/q/izSWsOvSv0")!
    private let appStoreURL = URL(string: "https://apps.apple.com/us/app/%E7%BA%A2%E7%AC%BA%E5%A2%A8%E8%AF%AD/id6768168121")!
    private let bilibiliProfileURL = URL(string: "https://bili2233.cn/EQjJDx3")!

    private var feedbackPageURL: URL {
        let base = URL(string: "https://cloudmantoua.top/post/hongjian-mtsk#feedback")!
        guard var components = URLComponents(string: "https://cloudmantoua.top/post/hongjian-mtsk") else { return base }
        let shortVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let buildNumber = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        let versionParam = buildNumber.isEmpty ? shortVersion : "\(shortVersion)（\(buildNumber)）"
        let device = UIDevice.current
        let envParam = "\(device.model) / \(device.systemName) \(device.systemVersion)"
        components.queryItems = [
            URLQueryItem(name: "appVersion", value: versionParam),
            URLQueryItem(name: "environment", value: envParam),
        ]
        components.fragment = "feedback"
        return components.url ?? base
    }
    @State private var showsAnnouncement = false
    private let xProfileURL = URL(string: "https://x.com/cloud8813942671")!

    private var appShortVersionText: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.0.0"
        return "v\(short)"
    }

    /// 版本号后面带括号标出 build，方便区分同版本的不同构建。
    private var appVersionText: String {
        guard let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty else {
            return appShortVersionText
        }
        return "\(appShortVersionText) (\(build))"
    }

    @State private var snapshot: ContributorSnapshot?
    @State private var loaded = false
    @State private var copiedVersion = false

    var body: some View {
        AboutCanvas {
            AboutHero {
                Image("AppIcon-Preview")
                    .resizable().frame(width: 78, height: 78)
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .shadow(color: .black.opacity(0.1), radius: 6, y: 3)
                Text("红笺墨语").font(.title.bold()).padding(.top, 10)
                Button {
                    UIPasteboard.general.string = appVersionText
                    copiedVersion = true
                } label: {
                    Text(copiedVersion ? String(localized: "版本号已复制") : appVersionText)
                        .font(.subheadline).foregroundStyle(InkPaper.secondaryText)
                        .frame(minHeight: AppControlMetrics.minimumTouchTarget)
                }
                .accessibilityHint("复制版本号")
                .task(id: copiedVersion) {
                    guard copiedVersion else { return }
                    do { try await Task.sleep(nanoseconds: 2_000_000_000) } catch { return }
                    copiedVersion = false
                }
            }
            AboutCard {
                if let snapshot {
                    ContributorStrip(snapshot: snapshot)
                } else if loaded {
                    actionRow("开源贡献者", icon: "person.2", url: ContributorSnapshot.repository.appendingPathComponent("graphs/contributors"))
                } else {
                    ProgressView().frame(maxWidth: .infinity, minHeight: 90)
                }
                Divider().padding(.horizontal, 16)
                Button { openURL(ContributorSnapshot.repository) } label: {
                    HStack(spacing: 12) {
                        GitHubMark(size: 28)
                        VStack(alignment: .leading, spacing: 3) {
                            Text("GitHub 源码仓库").font(.body.weight(.semibold))
                            Text(verbatim: "cloudmantou/mtsk-open-source")
                                .font(.footnote).foregroundStyle(InkPaper.secondaryText)
                        }
                        Spacer(minLength: 0)
                        AboutChevron(external: true)
                    }
                    .padding(.horizontal, 16).padding(.vertical, 14).contentShape(Rectangle())
                }
                .accessibilityIdentifier("about.sourceRepository")
            }
            AboutCard("帮助与反馈") {
                actionRow("意见反馈", icon: "ellipsis.bubble", url: feedbackPageURL)
                    .accessibilityHint("直达红笺墨语反馈页，查看回复与处理进度")
                rule
                actionRow("版本更新", icon: "arrow.up.circle", url: AppAnnouncements.officialWebsiteURL)
                    .accessibilityHint("前往官方网站查看更新")
                rule
                actionRow("公告", icon: "bell") { showsAnnouncement = true }
                    .accessibilityIdentifier("about.announcement")
                rule
                actionRow("官方网站", icon: "globe", url: AppAnnouncements.officialWebsiteURL,
                          detail: AppAnnouncements.officialWebsiteURL.host)
            }
            AboutCard("联系与交流") {
                actionRow("红笺墨语开发交流群", icon: "chevron.left.forwardslash.chevron.right",
                          url: developerGroupURL, detail: "QQ")
                    .accessibilityIdentifier("about.developerGroup")
                rule
                actionRow("联系我们", icon: "bubble.left.and.bubble.right", url: contactGroupURL,
                          detail: String(localized: "红笺墨语 QQ 群"))
                rule
                actionRow("在 X 上关注开发者", icon: "at", detail: didCopyXProfileLink
                          ? String(localized: "链接已复制 · @cloud8813942671") : "@cloud8813942671") {
                    isXProfileActionPresented = true
                }
                .accessibilityIdentifier("about.xProfile")
                rule
                actionRow("在哔哩哔哩关注开发者", icon: "play.tv", url: bilibiliProfileURL)
                    .accessibilityIdentifier("about.bilibiliProfile")
            }
            AboutCard("支持项目") {
                actionRow("App Store（美区）", icon: "app.badge", url: appStoreURL)
                    .accessibilityIdentifier("about.usAppStore")
                rule
                actionRow("分享 App", icon: "square.and.arrow.up", action: shareApp)
                rule
                actionRow("参与贡献", icon: "person.badge.plus", url: projectFile("CONTRIBUTING.md"))
            }
            AboutCard("诊断") {
                actionRow("发送日志", icon: "doc.text", subtitle: String(localized: "预览确认后导出最近日志与书源回放记录"),
                          action: buildDiagnosticPreview)
                    .accessibilityIdentifier("about.sendLogs")
                rule
                actionRow("重置运行日志", icon: "trash", subtitle: String(localized: "清空本机运行记录，从现在开始重新记录")) {
                    isResetRuntimeLogsConfirmPresented = true
                }
                .accessibilityIdentifier("about.resetRuntimeLogs")
                .alert("重置运行日志？", isPresented: $isResetRuntimeLogsConfirmPresented) {
                    Button("取消", role: .cancel) {}
                    Button("确认重置", role: .destructive) { confirmResetRuntimeLogs() }
                        .disabled(isLogOperationBusy)
                } message: {
                    Text("将清空本机运行日志并立即重新记录。书架、书源、阅读进度、下载内容和登录状态不受影响。已有导出文件、书源回放和系统崩溃记录会保留。")
                }
            }
            .disabled(isLogOperationBusy)
            AboutCard("条款与声明") {
                actionRow("隐私政策", icon: "hand.raised", url: AppAnnouncements.privacyPolicyURL)
                rule
                actionRow("用户协议", icon: "doc.plaintext", url: AppAnnouncements.termsOfServiceURL)
                rule
                actionRow("免责声明", icon: "info.circle") { isDisclaimerPresented = true }
                rule
                actionRow("开源许可", icon: "doc.text", url: projectFile("LICENSE"), detail: "GPL-3.0")
                rule
                actionRow("开源署名", icon: "person.2", url: projectFile("NOTICE.md"))
            }
            Text("© 2026 mantou 和红笺墨语贡献者")
                .font(.caption).foregroundStyle(InkPaper.secondaryText)
        }
        .task {
            let store = container.contributorStore
            snapshot = await store.local()
            loaded = true
            guard !ProcessInfo.processInfo.arguments.contains("-ui-testing") else { return }
            let fresh = await store.refresh()
            if !Task.isCancelled { snapshot = fresh }
        }
        .navigationTitle("关于我们")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button(action: shareApp) { Image(systemName: "square.and.arrow.up").foregroundStyle(InkPaper.primaryText) }
                    .accessibilityLabel("分享 App")
                    .disabled(isLogOperationBusy)
            }
        }
        .sheet(isPresented: $showsAnnouncement) {
            NavigationView {
                AnnouncementPage()
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            Button("完成") { showsAnnouncement = false }
                        }
                    }
            }
            .navigationViewStyle(.stack)
        }
        .background(SystemShareAnchor(presenter: sharePresenter).frame(width: 0, height: 0))
        .confirmationDialog("在 X 上关注开发者", isPresented: $isXProfileActionPresented, titleVisibility: .visible) {
            Button("打开 X 主页") {
                openURL(xProfileURL) { accepted in
                    if !accepted {
                        shareErrorMessage = String(localized: "无法打开 X 主页，请复制链接后在浏览器中访问。")
                    }
                }
            }
            Button("复制链接") {
                UIPasteboard.general.string = xProfileURL.absoluteString
                didCopyXProfileLink = true
            }
            Button("取消", role: .cancel) { }
        } message: {
            Text(xProfileURL.absoluteString)
        }
        .sheet(isPresented: $isDisclaimerPresented) {
            DisclaimerSheet()
        }
        .sheet(
            isPresented: Binding(
                get: { diagnosticPreview != nil },
                set: { isPresented in
                    if !isPresented {
                        diagnosticPreview = nil
                    }
                }
            ),
            onDismiss: {
                if let url = pendingDiagnosticShareURL {
                    pendingDiagnosticShareURL = nil
                    presentShare(items: [url], diagnostic: true)
                } else if let error = pendingDiagnosticError {
                    pendingDiagnosticError = nil
                    shareErrorMessage = error
                }
            }
        ) {
            if let preview = diagnosticPreview {
                DiagnosticPreviewSheet(
                    preview: preview,
                    excludedCategories: $diagnosticExcludedCategories,
                    excludingSensitive: $diagnosticExcludingSensitive,
                    onConfirm: confirmDiagnosticShare,
                    onCancel: { diagnosticPreview = nil }
                )
            }
        }
        .alert("提示", isPresented: Binding(
            get: { shareErrorMessage != nil },
            set: { if !$0 { shareErrorMessage = nil } }
        )) {
            Button("知道了", role: .cancel) { shareErrorMessage = nil }
        } message: {
            Text(shareErrorMessage ?? "")
        }
        .pageLifecycleLog("AboutPage") {
            "disclaimerPresented=\(isDisclaimerPresented), diagnosticPreviewPresented=\(diagnosticPreview != nil)"
        }
    }

    private var rule: some View { Divider().padding(.leading, 52) }

    private func projectFile(_ file: String) -> URL {
        ContributorSnapshot.repository.appendingPathComponent("blob/main").appendingPathComponent(file)
    }

    private func shareApp() {
        guard !isLogOperationBusy else { return }
        presentShare(items: ["红笺墨语 \(appShortVersionText)", AppAnnouncements.officialWebsiteURL])
    }

    private func actionRow(_ title: LocalizedStringKey, icon: String, url: URL? = nil,
                           detail: String? = nil, subtitle: String? = nil, action: @escaping () -> Void = {}) -> some View {
        Button {
            guard !isLogOperationBusy else { return }
            if let url { openURL(url) } else { action() }
        } label: {
            HStack(spacing: 12) {
                Image(systemName: icon).font(.system(size: 19)).frame(width: 24).foregroundStyle(AppPalette.accent)
                AppAdaptivePair {
                    VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                        Text(title)
                        if let subtitle {
                            Text(subtitle).font(.footnote).foregroundStyle(InkPaper.secondaryText)
                        }
                    }
                } second: {
                    if let detail {
                        Text(detail).font(.subheadline).foregroundStyle(InkPaper.secondaryText)
                    }
                }
                .multilineTextAlignment(.leading)
                AboutChevron(external: url != nil)
            }
            .padding(.horizontal, 16).padding(.vertical, 10).frame(minHeight: 54)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
    }


    /// 先搭预览快照再弹确认页；快照构建在后台线程，不卡 UI。
    private func buildDiagnosticPreview() {
        guard !isLogOperationBusy else { return }
        isBuildingPreview = true
        diagnosticExcludedCategories = []
        diagnosticExcludingSensitive = false
        let logger = container.logger
        Task {
            let preview = await Task.detached(priority: .userInitiated) {
                logger.buildExportPreview()
            }.value
            await MainActor.run {
                isBuildingPreview = false
                if !preview.hasExportableContent {
                    shareErrorMessage = String(localized: "暂无可导出的日志。")
                } else {
                    diagnosticPreview = preview
                }
            }
        }
    }

    private func confirmResetRuntimeLogs() {
        guard !isLogOperationBusy else { return }
        isResettingRuntimeLogs = true
        let logger = container.logger
        Task { @MainActor in
            defer { isResettingRuntimeLogs = false }
            do {
                try await logger.resetRuntimeLogs()
                diagnosticPreview = nil
                diagnosticExcludedCategories = []
                diagnosticExcludingSensitive = false
                shareErrorMessage = String(localized: "运行日志已重置，正在记录新日志")
            } catch {
                shareErrorMessage = String(localized: "运行日志未完全清空，请重试")
            }
        }
    }

    /// 预览页确认后才真正导出并调起系统分享。
    private func confirmDiagnosticShare() {
        guard diagnosticPreview != nil else { return }
        container.logger.log("diagnostic share preview confirmed", category: .diagnostic)
        do {
            let url = try container.logger.exportDiagnosticLog(
                excludingCategories: diagnosticExcludedCategories,
                excludingSensitive: diagnosticExcludingSensitive
            )
            pendingDiagnosticShareURL = url
            diagnosticPreview = nil
        } catch {
            pendingDiagnosticError = String(localized: "日志导出失败：\(error.localizedDescription)")
            diagnosticPreview = nil
        }
    }

    private func presentShare(items: [Any], diagnostic: Bool = false) {
        sharePresenter.present(items: items) { result in
            switch result {
            case .dismissed:
                if diagnostic {
                    container.logger.log("diagnostic share dismissed", category: .diagnostic)
                }
            case .unavailable:
                container.logger.log("system share unavailable: \(sharePresenter.failureReason ?? "unknown")", category: .diagnostic)
                shareErrorMessage = String(localized: "暂时无法打开分享，请关闭其他弹窗后重试。")
            }
        }
    }
}

/// 原生 sheet 展示的免责声明页面
private struct DisclaimerSheet: View {
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        CompatibleNavigationRoot {
            ScrollView {
                Text(redJianDisclaimerText)
                    .appFont(size: 15)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .lineSpacing(6)
                    .frame(maxWidth: 560, alignment: .leading)
                    .padding(.horizontal, 18)
                    .padding(.vertical, AppSpacing.large)
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .inkScrollBackground()
            .navigationTitle("免责声明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("知晓并同意") { dismiss() }
                        .buttonStyle(AppPressableButtonStyle())
                        .appFont(size: 16, weight: .medium)
                        .foregroundStyle(XiangseStyle.readerAccent)
                }
            }
        }
    }
}
