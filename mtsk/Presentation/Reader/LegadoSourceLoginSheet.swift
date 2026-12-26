//
//  LegadoSourceLoginSheet.swift
//  mtsk
//
//  Created by Codex on 2026/5/8.
//

import CryptoKit
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(WebKit)
import WebKit
#endif

struct SourceLoginSheetPayload: Identifiable {
    let source: StoredSource
    /// 呈现的认证事务身份：Host 凭它消费恢复，旧事务的延迟回调无法穿越。
    /// 必须用事务 ID 而不是 source.alias，否则同源新请求会复用同一个
    /// SwiftUI item 身份，旧表单与旧回调状态穿透到新请求。
    let requestID: UUID

    var id: UUID { requestID }
}

/// 登录脚本结束后登录页的去向（对标 Android SourceLoginDialog.login，
/// SourceLoginDialog.kt:168-191）：脚本没抛错就是登录成功，恢复原操作并关闭；
/// 抛错才留在页面显示原因。登录是否仍有效由状态标签另行核对，不卡关闭。
enum LegadoLoginSubmissionOutcome: Equatable {
    case authenticated
    case failed(reason: String)

    init(_ result: Result<Void, Error>) {
        switch result {
        case .success: self = .authenticated
        case .failure(let error): self = .failed(reason: error.localizedDescription)
        }
    }
}

/// 失败登录仅由表单存档引起的 loginInfo 摘要跃迁（不含任何账号、密码或表单原文）。
struct SourceFailedLoginFormTransition: Equatable, Sendable {
    let sourceAlias: String
    let requestID: UUID
    let beforeLoginInfoDigest: Data
    let afterLoginInfoDigest: Data

    static func loginInfoDigest(sourceKey: String, map: [String: String]) -> Data {
        let pairs = map.sorted { $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
            .joined(separator: "\u{1f}")
        return Data(SHA256.hash(data: Data("\(sourceKey)=\(pairs)".utf8)))
    }
}

struct LegadoSourceLoginSheet: View {
    private enum LoginMode: String {
        case form
        case web
    }

    /// 页面内互斥的操作。同一时刻只允许一个在途操作：
    /// 自定义按钮不是“提交登录”（对标 Android：它只是 result + action），
    /// 但它与登录共用脚本运行时，必须互斥，不能并发执行。
    private enum SheetOperation {
        case idle
        case configuring
        case submitting
        case button
        case signingOut
        case syncing
    }

    @Environment(\.dismiss) private var dismiss

    let payload: SourceLoginSheetPayload
    let service: LegadoAccessActionService
    var coordinator: SourceAuthenticationCoordinator? = nil
    /// 页面打开期间登记为前台书源，书源脚本的 java.toast 才会显示。
    var toastCenter: SourceScriptToastCenter? = nil
    /// 登录成功或清除登录状态时清掉该书源的“登录失效”标记。
    var loginRejections: SourceLoginRejectionStore? = nil
    var sourceRepository: SQLiteSourceRepository? = nil
    /// 登录成功、同站同步或退出登录时作废对应书源的响应缓存。
    var onInvalidateSourceCache: (([StoredSource]) -> Void)? = nil
    /// 登录失败但表单存档发生了变化时，向调用方上报仅含摘要的跃迁记录。
    var onFailedLoginFormWrite: ((SourceFailedLoginFormTransition) -> Void)? = nil
    let onAuthenticated: () -> Void

    @State private var rows: [LegadoLoginUIRow] = []
    @State private var values: [String: String] = [:]
    @State private var webRequest: URLRequest?
    @State private var mode: LoginMode = .form
    @State private var message: String?
    /// 页面操作互斥：任意时刻只允许一个在途操作，防重复提交。
    /// 登录、自定义按钮、清理会话、网页同步互相阻塞。
    @State private var operation: SheetOperation = .idle
    @State private var didConfigure = false
    /// 页面存活标记：onDisappear 后所有延迟回调直接丢弃，不调恢复、不 dismiss。
    /// 异源取代会重建页面（新 requestID），旧实例的回调靠它拦截。
    @State private var isActive = true
    /// 配置时的事务身份：在途操作完成时核对，防止旧回调穿越到新事务。
    @State private var configuredRequestID: UUID?
    @State private var toastScope: UUID?
#if canImport(WebKit)
    @State private var loginWebView: WKWebView?
    /// 退出登录后加一，让网页从清空的存储重新打开，旧页面的脚本不会再把 Cookie 写回来。
    @State private var webLoginGeneration = 0
#endif
    @State private var sameSiteSiblings: [StoredSource] = []
    @State private var syncToSameSiteSiblings = false

    private var isSubmitting: Bool { operation == .submitting }
    private var isSyncing: Bool { operation == .syncing }
    private var isBusy: Bool { operation != .idle }

    private var source: LegadoBookSource {
        LegadoExecutionSourceFactory.makeForAuthentication(from: payload.source)
    }

    private func webCandidateURLs(pageURL: URL?) -> [URL] {
        if let manualOrigin = LegadoAccessActionService.manualSiteLoginRequest(for: source)?.url {
            return [manualOrigin]
        }
        return [pageURL, webRequest?.url, LegadoAccessActionService.siteRootURL(for: source.bookSourceUrl)]
            .compactMap { $0 }
    }

    private var hasFormLogin: Bool {
        rows.contains { $0.type.lowercased() != "button" }
    }

    var body: some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                if source.isLoginUiV2() {
                    LegadoLoginUiV2Form(
                        source: source, service: service,
                        isCurrent: { isActive && (coordinator.map { $0.pending?.id == payload.requestID } ?? true) },
                        onClosed: {
                            guard isActive, coordinator.map({ $0.pending?.id == payload.requestID }) ?? true else { return }
                            finishLogin()
                        }
                    )
                } else if operation == .configuring {
                    ProgressView("正在加载登录页面…")
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if rows.isEmpty && webRequest == nil {
                    emptyState
                } else {
                    if rows.isEmpty == false && webRequest != nil {
                        AppSegmentedControl(
                            options: [
                                (LoginMode.form, String(localized: "表单")),
                                (LoginMode.web, String(localized: "网页"))
                            ],
                            selection: $mode,
                            style: .surface,
                            height: 34
                        )
                        .padding([.horizontal, .top], AppSpacing.standard)
                    }

                    if mode == .form, let message {
                        HStack(alignment: .top, spacing: 10) {
                            if isBusy { ProgressView() }
                            Text(message)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        .padding(.horizontal, AppSpacing.standard)
                        .padding(.vertical, 10)
                        .accessibilityElement(children: .combine)
                    }
                    content
                }
            }
            .navigationTitle(source.bookSourceName)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") {
                        closeLoginSheet()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    if !source.isLoginUiV2() { confirmationButton }
                }
            }
        }
        .sourceScriptToastHost(toastCenter)
        .onAppear {
            isActive = true
            if !source.isLoginUiV2() { configureIfNeeded() }
            if toastScope == nil, let toastCenter {
                toastScope = toastCenter.beginForegroundScope(
                    sourceKey: SourceScriptToastCenter.scopeKey(
                        bookSourceUrl: source.bookSourceUrl,
                        bookSourceName: source.bookSourceName
                    )
                )
            }
        }
        .onDisappear {
            isActive = false
            if let toastScope {
                toastCenter?.endForegroundScope(toastScope)
            }
            toastScope = nil
        }
        .task(id: payload.id) {
            syncToSameSiteSiblings = false
            let authSource = LegadoExecutionSourceFactory.makeForAuthentication(from: payload.source)
            guard LegadoAccessActionService.isNativeXBS(payload.source),
                  let sourceRepository,
                  let host = LegadoAccessActionService.siteRootURL(for: authSource.bookSourceUrl)?.host?.lowercased(),
                  !host.isEmpty,
                  let candidates = try? await sourceRepository.fetchEnabledNativeXBSSources(matchingHost: host) else {
                sameSiteSiblings = []
                return
            }
            guard !Task.isCancelled else { return }
            sameSiteSiblings = LegadoAccessActionService.sameSiteXBSSiblings(
                for: payload.source,
                among: candidates
            )
        }
    }

    @ViewBuilder
    private var content: some View {
        switch mode {
        case .form:
            formLoginContent
        case .web:
            webLoginContent
        }
    }

    private var formLoginContent: some View {
        Form {
            Section {
                if rows.isEmpty {
                    Text("该书源未提供表单字段")
                        .foregroundStyle(.secondary)
                } else {
                    // 按书源声明顺序渲染，不把输入与按钮拆到两个 Section：
                    // 字段 name 同时是提交键，顺序是书源契约的一部分。
                    // 书源用 flexbox 样式声明并排 / 占宽（如「登录 | 退出 | 账号信息」同一行），
                    // 在这里按同样的规则折行；没写样式的书源仍是每行一项。
                    let lines = LegadoLoginFormLayout.layout(rows)
                    ForEach(0..<lines.count, id: \.self) { lineIndex in
                        let line = lines[lineIndex]
                        LoginFormFlowRow(fractions: line.map(\.fraction)) { index in
                            formItem(line[index].row)
                        }
                        .listRowInsets(EdgeInsets(top: 4, leading: AppSpacing.standard, bottom: 4, trailing: AppSpacing.standard))
                    }
                }
            }

            Section {
                Button("清除登录状态", role: .destructive) {
                    signOut()
                }
                .disabled(isBusy)
            } footer: {
                Text("清除该书源保存的账号、登录 Header，以及本站和书源脚本写过的网站的会话 Cookie（含 WebKit 存储）。仅影响当前书源，同站其他书源不受影响。")
            }

        }
        .appSettingsSurface()
    }

    @ViewBuilder
    private var webLoginContent: some View {
        if let webRequest {
            #if canImport(WebKit)
            VStack(spacing: 0) {
                HStack(alignment: .top) {
                    Text(message ?? "请在页面内完成登录，完成后点右上“同步并继续”")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button("清除", role: .destructive) {
                        signOut()
                    }
                    .disabled(isBusy)
                    .font(.footnote)
                }
                .padding([.horizontal, .top], AppSpacing.standard)
                HStack {
                    Button("后退") { loginWebView?.goBack() }
                    Button("前进") { loginWebView?.goForward() }
                    Spacer()
                    Button("刷新") { loginWebView?.reload() }
                }
                .font(.footnote)
                .padding(.horizontal, AppSpacing.standard)
                .padding(.vertical, AppSpacing.small)
                if !sameSiteSiblings.isEmpty {
                    VStack(alignment: .leading, spacing: 2) {
                        Toggle(
                            "同步登录状态到同站 XBS 书源（\(sameSiteSiblings.count) 个）",
                            isOn: $syncToSameSiteSiblings
                        )
                        .font(.footnote)
                        Text(sameSiteSiblingSummary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    .padding(.horizontal, AppSpacing.standard)
                    .padding(.bottom, AppSpacing.small)
                }
                LegadoWebLoginView(
                    sourceKey: source.bookSourceUrl,
                    request: webRequest,
                    onWebViewCreated: { created in
                        DispatchQueue.main.async { loginWebView = created }
                    },
                    onCookiesUpdated: { cookies, pageURL in
                        let stored = service.storeWebLoginCookies(
                            cookies,
                            candidateURLs: webCandidateURLs(pageURL: pageURL),
                            sourceKey: source.bookSourceUrl
                        )
                        if stored > 0 {
                            message = "已保存 \(stored) 个本站会话 Cookie，尚未验证"
                        } else {
                            message = "未采集到本站会话 Cookie，尚未验证"
                        }
                    }
                )
                .id([AnyHashable(webRequest), AnyHashable(webLoginGeneration)])
                .ignoresSafeArea(edges: .bottom)
            }
            #else
            Text("当前平台不支持网页登录")
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            #endif
        } else {
            emptyState
        }
    }

    private var emptyState: some View {
        VStack(spacing: AppSpacing.compact) {
            Text("当前书源没有可用的登录入口")
                .font(.headline)
            Text(message ?? "书源未声明 loginUi 或可解析的 loginUrl。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .padding(AppSpacing.extraLarge)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    @ViewBuilder
    private var confirmationButton: some View {
        switch mode {
        case .form:
            Button(hasFormLogin ? (isSubmitting ? "登录中" : "保存并登录") : "继续") {
                if hasFormLogin { submitForm() } else { continueWithoutForm() }
            }
            .disabled(isBusy || rows.isEmpty)
        case .web:
            Button(isSyncing ? "同步中" : "同步并继续") {
                syncWebSessionAndContinue()
            }
            .disabled(isBusy)
        }
    }

    @ViewBuilder
    private func formItem(_ row: LegadoLoginUIRow) -> some View {
        if LegadoLoginFormLayout.isPlaceholderButton(row) {
            Text(row.name.trimmingCharacters(in: .whitespacesAndNewlines))
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, AppSpacing.small)
        } else if row.type.lowercased() == "button" {
            Button {
                runButton(row)
            } label: {
                Text(row.name.isEmpty ? "执行" : row.name.trimmingCharacters(in: .whitespacesAndNewlines))
                    .font(.subheadline)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: .infinity, minHeight: 38)
                    .background(
                        RoundedRectangle(cornerRadius: AppRadius.small, style: .continuous)
                            .fill(Color(.secondarySystemFill))
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.borderless)
            .disabled(isBusy)
        } else {
            inputField(for: row)
        }
    }

    @ViewBuilder
    private func inputField(for row: LegadoLoginUIRow) -> some View {
        let title = row.name.isEmpty ? "字段" : row.name
        let kind = row.type.lowercased()
        if (kind == "select" || kind == "toggle"), !row.chars.isEmpty {
            let selectionBinding = Binding<String>(
                get: { values[row.name, default: row.defaultValue ?? row.chars.first ?? ""] },
                set: { newValue in
                    let previousValue = values[row.name] ?? row.defaultValue ?? row.chars.first ?? ""
                    values[row.name] = newValue
                    guard newValue != previousValue else { return }
                    if let action = row.action?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !action.isEmpty {
                        runRowAction(row, triggeredBySelection: true)
                    }
                }
            )
            Picker(title, selection: selectionBinding) {
                ForEach(row.chars, id: \.self) { Text($0).tag($0) }
            }
            .pickerStyle(.menu)
            .disabled(isBusy)
        } else if kind == "password" {
            SecureField(title, text: binding(for: row.name))
                .textContentType(.password)
        } else {
            TextField(title, text: binding(for: row.name))
                .textInputAutocapitalization(.never)
                .disableAutocorrection(true)
        }
    }

    private func binding(for key: String) -> Binding<String> {
        Binding(
            get: { values[key] ?? "" },
            set: { values[key] = $0 }
        )
    }

    private func canAcceptResult(for requestID: UUID) -> Bool {
        guard isActive, configuredRequestID == requestID else { return false }
        // 下滑关闭先清除事务，onDisappear 可能稍后才到达。
        // 此间的网络/脚本结果不能恢复业务或关闭另一个登录页。
        return coordinator.map { $0.pending?.id == requestID } ?? true
    }

    private func closeLoginSheet() {
        // 先消费关闭意图，再发 UIKit/SwiftUI 的 dismiss。单独 dismiss
        // 可能在状态更新后重弹；后台登录的晚到结果也不能恢复已取消的事务。
        isActive = false
        configuredRequestID = nil
        coordinator?.cancel(requestID: payload.requestID)
        dismiss()
    }

    private func configureIfNeeded() {
        guard !didConfigure else { return }
        didConfigure = true
        configuredRequestID = payload.requestID
        let currentSource = source
        let capturedID = payload.requestID
        let currentService = service
        operation = .configuring
        // 动态 loginUi 可能执行脚本或请求，不能阻塞主线程。
        DispatchQueue.global(qos: .userInitiated).async {
            var configuredRows: [LegadoLoginUIRow] = []
            var configuredWebRequest: URLRequest?
            var issues: [String] = []
            do { configuredRows = try currentService.loadLoginRows(for: currentSource) }
            catch { issues.append("表单配置错误：\(error.localizedDescription)") }
            do { configuredWebRequest = try currentService.buildWebLoginURLRequest(source: currentSource) ?? LegadoAccessActionService.manualSiteLoginRequest(for: currentSource) }
            catch { issues.append("网页登录配置错误：\(error.localizedDescription)") }
            let storedValues = currentService.storedLoginValues(for: currentSource)
            DispatchQueue.main.async {
                guard self.canAcceptResult(for: capturedID) else { return }
                self.rows = configuredRows
                self.values = LegadoLoginUIRow.valuesApplyingDefaults(rows: configuredRows, stored: storedValues)
                self.webRequest = configuredWebRequest
                self.mode = configuredRows.isEmpty && configuredWebRequest != nil ? .web : .form
                self.message = issues.isEmpty ? nil : issues.joined(separator: "\n")
                self.operation = .idle
            }
        }
    }

    /// 只有按钮、没有输入项的表单：“继续”直接恢复原操作并关闭，
    /// 与 Android 确认菜单一致，不再先做登录校验。
    private func continueWithoutForm() {
        guard operation == .idle, canAcceptResult(for: payload.requestID) else { return }
        finishLogin()
    }

    /// 登录完成：先清掉“登录失效”标记与对应书源的响应缓存（恢复的原操作若再被拒会重新标记），
    /// 再恢复原操作并关闭页面。
    private func finishLogin(affectedSiblings: [StoredSource] = []) {
        loginRejections?.clear(alias: payload.source.alias)
        onInvalidateSourceCache?([payload.source] + affectedSiblings)
        onAuthenticated()
        dismiss()
    }

    private func submitForm() {
        guard operation == .idle else { return }
        // 取消 Task 不代表在途脚本/网络立即停止；至少保证过期回调不恢复业务、
        // 不 dismiss 可能已属于新事务的页面。核对点：页面存活 + 事务身份一致。
        let capturedID = payload.requestID
        operation = .submitting
        message = "正在连接书源服务器并登录，请稍候…"
        coordinator?.notifyAuthenticating(requestID: capturedID)
        // 登录脚本可能包含网络请求或等待验证（startBrowserAwait 在主线程
        // 会退化为“外部打开 + 立即重请求”，不等用户完成）。切到后台线程执行，
        // 让等待语义生效，同时避免阻塞 UI。
        let currentSource = source
        let currentValues = values
        let currentService = service
        let payloadAlias = payload.source.alias
        Task.detached(priority: .userInitiated) {
            let storedBefore = currentService.storedLoginValues(for: currentSource)
            let beforeDigest = SourceFailedLoginFormTransition.loginInfoDigest(
                sourceKey: currentSource.bookSourceUrl,
                map: storedBefore
            )
            let outcome = LegadoLoginSubmissionOutcome(Result {
                try currentService.performLogin(source: currentSource, values: currentValues)
            })
            let storedAfter = currentService.storedLoginValues(for: currentSource)
            let afterDigest = SourceFailedLoginFormTransition.loginInfoDigest(
                sourceKey: currentSource.bookSourceUrl,
                map: storedAfter
            )
            // 脚本的 java.toast 先经 DispatchQueue.main 投递，这里也排在主线程上，
            // 所以关闭前提示已被接收；弹窗关闭后由根视图继续显示完。
            await MainActor.run {
                guard self.canAcceptResult(for: capturedID) else { return }
                self.operation = .idle
                switch outcome {
                case .authenticated:
                    self.finishLogin()
                case .failed(let reason):
                    if beforeDigest != afterDigest {
                        self.onFailedLoginFormWrite?(
                            SourceFailedLoginFormTransition(
                                sourceAlias: payloadAlias,
                                requestID: capturedID,
                                beforeLoginInfoDigest: beforeDigest,
                                afterLoginInfoDigest: afterDigest
                            )
                        )
                    }
                    self.message = "登录失败：\(reason)"
                    self.coordinator?.notifyVerificationFailed(requestID: capturedID, reason: reason)
                }
            }
        }
    }

    private func runButton(_ row: LegadoLoginUIRow) {
        runRowAction(row, triggeredBySelection: false)
    }

    private func runRowAction(_ row: LegadoLoginUIRow, triggeredBySelection: Bool) {
        if !triggeredBySelection, service.isLoginSubmission(row: row, source: source) {
            submitForm()
            return
        }
        // 自定义按钮 / select / toggle 联动不是“提交登录”：只传 result + action，
        // 不隐式保存账号、不执行 login()（对标 Android handleButtonClick）。
        // 但与登录共用脚本运行时，必须互斥，且同样受过期拦截。
        guard operation == .idle else { return }
        let capturedID = payload.requestID
        let currentSource = source
        let currentValues = values
        let currentService = service
        operation = .button
        message = triggeredBySelection ? nil : "执行中…"
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let storedBefore = currentService.storedLoginValues(for: currentSource)
                let url = try currentService.performLoginButtonAction(
                    source: currentSource,
                    row: row,
                    values: currentValues
                )
                let refreshedRows = try currentService.loadLoginRows(for: currentSource)
                let storedAfter = currentService.storedLoginValues(for: currentSource)
                DispatchQueue.main.async {
                    guard self.canAcceptResult(for: capturedID) else { return }
                    self.operation = .idle
                    self.rows = refreshedRows
                    // 只合并本次动作真正改写过的已保存键值，避免尚未提交的下拉/开关选择被旧存档覆盖回去。
                    for (key, saved) in storedAfter where storedBefore[key] != saved {
                        self.values[key] = saved
                    }
                    self.values = LegadoLoginUIRow.valuesApplyingDefaults(rows: refreshedRows, stored: self.values)
                    if let url {
                        if ["http", "https"].contains(url.scheme?.lowercased() ?? "") {
                            self.webRequest = URLRequest(url: url)
                            #if canImport(WebKit)
                            self.loginWebView = nil
                            #endif
                            self.mode = .web
                            self.message = "请在页面内完成操作，然后同步并继续"
                        } else {
                            #if canImport(UIKit)
                            UIApplication.shared.open(url)
                            #endif
                            self.message = "已打开链接"
                        }
                    } else if !triggeredBySelection {
                        self.message = "操作已执行"
                    }
                }
            } catch {
                let failure = error
                DispatchQueue.main.async {
                    guard self.canAcceptResult(for: capturedID) else { return }
                    self.operation = .idle
                    self.message = "操作失败：\(failure.localizedDescription)"
                }
            }
        }
    }

    /// 清除登录状态（对标 Android 登录菜单“删除登录头”，并扩展到全部会话）。
    /// 只清除本地会话，不触发原操作恢复，也不会关闭页面。
    private func signOut() {
        guard operation == .idle else { return }
        let capturedID = payload.requestID
        operation = .signingOut
        message = "正在清除…"
        let currentSource = source
        let currentService = service
        Task {
            let result = await currentService.signOut(source: currentSource)
            await MainActor.run {
                guard self.canAcceptResult(for: capturedID) else { return }
                self.operation = .idle
                self.loginRejections?.clear(alias: self.payload.source.alias)
                self.onInvalidateSourceCache?([self.payload.source])
                self.values = currentService.storedLoginValues(for: currentSource)
                #if canImport(WebKit)
                if self.mode == .web {
                    self.loginWebView = nil
                    self.webLoginGeneration += 1
                }
                #endif
                let cookies = result.removedSessionCookies + result.removedWebCookies
                self.message = "已清除登录状态（会话 Cookie \(cookies) 个），尚未验证"
            }
        }
    }

#if canImport(WebKit)
    /// “同步并继续”完成屏障：点击时再做一次最终 Cookie 同步，同步结束后恢复
    /// 原操作并关闭。对标 Android WebViewLoginFragment 的确认菜单：确认不等于
    /// 认证成功检测，不再用登录校验卡住关闭。
    private func syncWebSessionAndContinue() {
        guard operation == .idle else { return }
        let capturedID = payload.requestID
        guard let webView = loginWebView else {
            message = "网页尚未加载完成，请稍后再试"
            return
        }
        operation = .syncing
        message = "正在同步会话…"
        coordinator?.notifyAuthenticating(requestID: capturedID)
        let currentSource = source
        let currentService = service
        let pageURL = webView.url ?? webRequest?.url
        let candidateURLs = webCandidateURLs(pageURL: pageURL)
        let shouldSyncSiblings = syncToSameSiteSiblings
        let siblingTargets = sameSiteSiblings
        webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { cookies in
            if !candidateURLs.isEmpty {
                currentService.storeWebLoginCookies(
                    cookies,
                    candidateURLs: candidateURLs,
                    sourceKey: currentSource.bookSourceUrl
                )
            }
            if shouldSyncSiblings, !siblingTargets.isEmpty {
                currentService.syncWebLoginCookies(
                    from: currentSource.bookSourceUrl,
                    to: siblingTargets,
                    urls: candidateURLs
                )
            }
            Task {
                await MainActor.run {
                    guard self.canAcceptResult(for: capturedID) else { return }
                    if shouldSyncSiblings {
                        for sibling in siblingTargets {
                            self.loginRejections?.clear(alias: sibling.alias)
                        }
                    }
                    self.operation = .idle
                    self.finishLogin(affectedSiblings: shouldSyncSiblings ? siblingTargets : [])
                }
            }
        }
    }

    private var sameSiteSiblingSummary: String {
        let preview = sameSiteSiblings.prefix(3).map(\.source.sourceName).joined(separator: "、")
        let suffix = sameSiteSiblings.count > 3 ? " 等" : ""
        return "默认按书源隔离；开启后「同步并继续」将同时写入：\(preview)\(suffix)"
    }
#else
    private func syncWebSessionAndContinue() {
        finishLogin()
    }
#endif
}

#if canImport(WebKit)
private struct LegadoWebLoginView: UIViewRepresentable {
    /// Whose cookies the page starts with (the source being logged in to).
    let sourceKey: String
    let request: URLRequest
    let onWebViewCreated: (WKWebView) -> Void
    let onCookiesUpdated: ([HTTPCookie], URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(request: request, onCookiesUpdated: onCookiesUpdated)
    }

    func makeUIView(context: Context) -> WKWebView {
        let configuration = WKWebViewConfiguration()
        // 本书源自己的网站数据存储（与 WebViewRunner 允许凭据分支同一个）：
        // 别的书源写进 WebKit 的 Cookie 在这里看不到，这里的也不会流到别的书源。
        // 跨启动的登录态靠下面从本书源 Cookie 分区注入。
        configuration.websiteDataStore = SourceWebsiteDataStoreProvider.shared.dataStore(forSourceKey: sourceKey)
        let webView = WKWebView(frame: .zero, configuration: configuration)
        // 与引擎一致：使用请求既定的 UA，而不是 WebKit 默认 UA。
        // 初始 URLRequest 带 Cookie 不等于后续跳转/页面脚本会话一致，
        // 最终一致性由 didFinish 同步 + “同步并继续”完成屏障保证。
        if let userAgent = request.value(forHTTPHeaderField: "User-Agent"),
           !userAgent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            webView.customUserAgent = userAgent
        }
        webView.navigationDelegate = context.coordinator
        webView.uiDelegate = context.coordinator
        let group = DispatchGroup()
        let jar = CookieManager.shared.jar(forSourceKey: sourceKey)
        var seedURLs: [URL] = []
        if let url = request.url { seedURLs.append(url) }
        if let root = LegadoAccessActionService.siteRootURL(for: sourceKey) { seedURLs.append(root) }
        for host in CookieManager.shared.cookieHosts(writtenBy: sourceKey) {
            if let hostURL = URL(string: "https://\(host)/") {
                seedURLs.append(hostURL)
            }
        }
        var injectedKeys: Set<String> = []
        for url in seedURLs {
            for cookie in jar.httpCookies(for: url) {
                let key = "\(cookie.name)\u{0}\(cookie.domain)\u{0}\(cookie.path)"
                guard injectedKeys.insert(key).inserted else { continue }
                group.enter()
                configuration.websiteDataStore.httpCookieStore.setCookie(cookie) { group.leave() }
            }
        }
        group.notify(queue: .main) { webView.load(request) }
        onWebViewCreated(webView)
        return webView
    }

    func updateUIView(_ webView: WKWebView, context: Context) {}

    final class Coordinator: NSObject, WKNavigationDelegate, WKUIDelegate {
        var request: URLRequest
        private let onCookiesUpdated: ([HTTPCookie], URL) -> Void

        init(request: URLRequest, onCookiesUpdated: @escaping ([HTTPCookie], URL) -> Void) {
            self.request = request
            self.onCookiesUpdated = onCookiesUpdated
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            let pageURL = webView.url ?? request.url
            guard let pageURL else { return }
            webView.configuration.websiteDataStore.httpCookieStore.getAllCookies { [onCookiesUpdated] cookies in
                DispatchQueue.main.async {
                    onCookiesUpdated(cookies, pageURL)
                }
            }
        }

        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
            if navigationAction.targetFrame == nil { webView.load(navigationAction.request) }
            return nil
        }

        private func presenter(for webView: WKWebView) -> UIViewController? {
            var responder: UIResponder? = webView
            while let current = responder {
                if let controller = current as? UIViewController { return controller }
                responder = current.next
            }
            return nil
        }

        func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
            guard let presenter = presenter(for: webView) else { completionHandler(); return }
            let alert = UIAlertController(title: webView.title, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler() })
            presenter.present(alert, animated: true)
        }

        func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                     initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
            guard let presenter = presenter(for: webView) else { completionHandler(false); return }
            let alert = UIAlertController(title: webView.title, message: message, preferredStyle: .alert)
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in completionHandler(true) })
            presenter.present(alert, animated: true)
        }

        func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                     defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                     completionHandler: @escaping (String?) -> Void) {
            guard let presenter = presenter(for: webView) else { completionHandler(nil); return }
            let alert = UIAlertController(title: webView.title, message: prompt, preferredStyle: .alert)
            alert.addTextField { $0.text = defaultText }
            alert.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
            alert.addAction(UIAlertAction(title: "确定", style: .default) { _ in
                completionHandler(alert.textFields?.first?.text)
            })
            presenter.present(alert, animated: true)
        }
    }
}
#endif


/// 一行内按比例并排的容器：宽度来自父视图实际提供的宽度，不依赖屏幕尺寸。
private struct LoginFormFlowRow<Content: View>: View {
    let fractions: [Double]
    let content: (Int) -> Content
    private let spacing: CGFloat = 8

    var body: some View {
        if fractions.count == 1 {
            content(0)
        } else {
            LoginFormFlowGeometry(fractions: fractions, spacing: spacing, content: content)
        }
    }
}

private struct LoginFormFlowGeometry<Content: View>: View {
    let fractions: [Double]
    let spacing: CGFloat
    let content: (Int) -> Content

    var body: some View {
        GeometryReader { proxy in
            let usable = max(proxy.size.width - spacing * CGFloat(max(fractions.count - 1, 0)), 0)
            HStack(spacing: spacing) {
                ForEach(0..<fractions.count, id: \.self) { index in
                    content(index).frame(width: floor(usable * fractions[index]))
                }
            }
            .frame(width: proxy.size.width, alignment: .leading)
        }
        .frame(height: 40)
    }
}
