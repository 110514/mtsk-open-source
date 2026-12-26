//
//  RSSSubscriptionsPage.swift
//  mtsk
//
//  Created by Codex on 2026/5/10.
//

import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

private struct RSSSubscriptionSection: Identifiable {
    let id: String
    let subscriptions: [RSSSubscription]
}

struct RSSSubscriptionsPage: View {
    @State private var subscriptionURL = ""
    @State private var subscriptionTitle = ""
    @State private var subscriptions: [RSSSubscription] = []
    @State private var selectedSubscriptionID: String?
    @State private var articles: [RSSArticleRecord] = []
    @State private var feedInfo: LegadoRSSFeedInfo?
    @State private var isLoading = false
    @State private var isLoadingArticleContent = false
    @State private var errorMessage: String?
    @State private var showsImportSheet = false
    @State private var importErrorMessage: String?
    @State private var selectedArticle: RSSArticleRecord?
    @State private var rssLoginSource: LegadoRSSRuleSource?
    private let store = RSSSubscriptionStore()
    private let rssRuleEngine: LegadoRSSRuleEngine
    private let accessActionService: LegadoAccessActionService

    init(container: DependencyContainer) {
        self.rssRuleEngine = LegadoRSSRuleEngine(
            analyzer: LegadoRuleAnalyzer(
                htmlXPathParser: container.htmlXPathParser,
                jsonPathParser: container.jsonPathParser,
                javaScriptRuntime: container.javaScriptRuntime,
                urlNormalizer: container.urlNormalizer
            )
        )
        self.accessActionService = container.legadoAccessActionService
    }

    var body: some View {
        List {
            if let errorMessage {
                Section("错误") {
                    Text(errorMessage)
                        .font(.footnote)
                        .foregroundStyle(.red)
                }
            }

            if subscriptions.isEmpty {
                emptySubscriptionsSection
            } else {
                articlesSection
                subscriptionsSection

                if let subscription = selectedSubscription,
                   let ruleSource = subscription.ruleSource {
                    Section("规则源管理") {
                        infoRow("分组", value: ruleSource.sourceGroup?.nonEmpty ?? "默认")
                        infoRow("排序", value: "\(ruleSource.customOrder ?? 0)")
                        if let variableComment = ruleSource.variableComment?.nonEmpty {
                            VStack(alignment: .leading, spacing: AppSpacing.xSmall) {
                                Text("变量说明")
                                Text(variableComment)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                        }
                        if ruleSource.loginUi?.nonEmpty != nil || ruleSource.loginUrl?.nonEmpty != nil {
                            Button {
                                rssLoginSource = ruleSource
                            } label: {
                                Label("登录", systemImage: "person.badge.key")
                            }
                            .buttonStyle(.borderless)
                        }
                    }
                }

                if let feedInfo {
                    Section("订阅信息") {
                        infoRow("标题", value: feedInfo.title)
                        if let link = feedInfo.link, !link.isEmpty {
                            infoRow("链接", value: link)
                        }
                        infoRow("条目", value: "\(feedInfo.entries.count)")
                    }
                }
            }
        }
        .appSettingsSurface()
        .navigationTitle("RSS 订阅")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                Button {
                    importErrorMessage = nil
                    showsImportSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加订阅")
                .accessibilityIdentifier("rss.addSubscription")
            }
        }
        .onAppear {
            reloadLocalData()
        }
        .sheet(isPresented: $showsImportSheet) {
            importSubscriptionSheet
        }
        .sheet(item: $selectedArticle) { article in
            RSSArticleReaderPage(article: article)
        }
        .sheet(item: $rssLoginSource) { source in
            LegadoRSSLoginSheet(source: source, service: accessActionService) {
                if let subscription = selectedSubscription {
                    Task { await refresh(subscription) }
                }
            }
        }
        .pageLifecycleLog("RSSSubscriptionsPage") {
            "subscriptions=\(subscriptions.count) articles=\(articles.count) loading=\(isLoading)"
        }
    }

    private var emptySubscriptionsSection: some View {
        Section {
            VStack(alignment: .leading, spacing: AppSpacing.small) {
                Text("暂无订阅")
                    .font(.headline)
                Text("点击右上角「+」或下方按钮添加 RSS/ATOM 链接，也可从剪贴板导入 Legado RSS 规则源。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .padding(.vertical, 4)

            Button {
                importErrorMessage = nil
                showsImportSheet = true
            } label: {
                Label("添加或导入订阅", systemImage: "plus.circle")
            }
            .disabled(isLoading)

            Button {
                guard let json = UIPasteboard.general.string?.nonEmpty else {
                    errorMessage = String(localized: "剪贴板没有规则源内容。")
                    return
                }
                Task { _ = await addRuleSourceSubscription(json, reportToSheet: false) }
            } label: {
                Label("从剪贴板导入规则源", systemImage: "doc.on.clipboard")
            }
            .disabled(isLoading)
        } header: {
            Text("开始使用")
        }
    }

    private var articlesSection: some View {
        Section {
            if selectedSubscriptionID == nil {
                Text("选择一个订阅查看文章")
                    .foregroundStyle(.secondary)
            } else if articles.isEmpty {
                Text("当前订阅暂无文章")
                    .foregroundStyle(.secondary)
            } else {
                if let subscription = selectedSubscription,
                   subscription.ruleSource != nil {
                    Button {
                        Task { await loadNextRulePage(subscription) }
                    } label: {
                        Label("加载规则源下一页", systemImage: "arrow.down.doc")
                    }
                    .disabled(isLoading)
                }
                ForEach(articles.prefix(80)) { article in
                    Button {
                        Task { await openArticle(article) }
                    } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack(alignment: .firstTextBaseline) {
                                Text(article.title.isEmpty ? "无标题" : article.title)
                                    .font(.subheadline.weight(article.read ? .regular : .semibold))
                                    .foregroundStyle(.primary)
                                if !article.read {
                                    Text("未读")
                                        .font(.caption2.weight(.semibold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.accentColor.opacity(0.14), in: Capsule())
                                        .foregroundStyle(Color.accentColor)
                                }
                            }
                            if let author = article.author, !author.isEmpty {
                                Text(author)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if !article.displayText.isEmpty {
                                Text(article.displayText)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(3)
                            }
                            if let link = article.link, !link.isEmpty {
                                Text(link)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .lineLimit(1)
                            }
                        }
                        .padding(.vertical, 3)
                    }
                }
            }
        } header: {
            HStack {
                if let subscription = selectedSubscription {
                    Text("文章 · \(subscription.title.isEmpty ? subscription.url : subscription.title)")
                        .lineLimit(1)
                } else {
                    Text("文章")
                }
                Spacer()
                if let subscription = selectedSubscription {
                    Button {
                        Task { await refresh(subscription) }
                    } label: {
                        if isLoading {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(isLoading)
                    .accessibilityLabel("刷新当前订阅")
                }
            }
        }
    }

    private var subscriptionsSection: some View {
        Section("订阅列表") {
            ForEach(subscriptionSections) { section in
                DisclosureGroup(section.id) {
                    ForEach(section.subscriptions) { subscription in
                        rssSubscriptionRow(subscription)
                    }
                }
            }
        }
    }

    private var importSubscriptionSheet: some View {
        CompatibleNavigationRoot {
            Form {
                Section("从链接导入订阅") {
                    TextField("订阅名称（可空）", text: $subscriptionTitle)
                    TextField("https://example.com/feed.xml", text: $subscriptionURL)
                        .textInputAutocapitalization(.never)
                        .disableAutocorrection(true)
                        .keyboardType(.URL)

                    Button {
                        Task {
                            if await addOrRefreshSubscription(reportToSheet: true) {
                                showsImportSheet = false
                            }
                        }
                    } label: {
                        if isLoading {
                            HStack(spacing: AppSpacing.small) {
                                ProgressView()
                                Text("正在读取订阅…")
                            }
                        } else {
                            Label("导入并刷新", systemImage: "tray.and.arrow.down")
                        }
                    }
                    .disabled(isLoading)
                }

                Section {
                    Button {
                        guard let json = UIPasteboard.general.string?.nonEmpty else {
                            importErrorMessage = String(localized: "剪贴板没有规则源内容。")
                            return
                        }
                        Task {
                            if await addRuleSourceSubscription(json, reportToSheet: true) {
                                showsImportSheet = false
                            }
                        }
                    } label: {
                        Label("从剪贴板导入规则源", systemImage: "doc.on.clipboard")
                    }
                    .disabled(isLoading)
                } header: {
                    Text("Legado RSS 规则源")
                } footer: {
                    Text("支持 Android 阅读的 RssSource JSON：ruleArticles、ruleTitle、ruleDescription、ruleImage、ruleLink、ruleContent 等会按同一套规则引擎解析。")
                }

                if let importErrorMessage {
                    Section("错误") {
                        Text(importErrorMessage)
                            .font(.footnote)
                            .foregroundStyle(.red)
                    }
                }
            }
            .appSettingsSurface()
            .navigationTitle("添加订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { showsImportSheet = false }
                }
            }
        }
    }

    private func rssSubscriptionRow(_ subscription: RSSSubscription) -> some View {
        let isSelected = selectedSubscriptionID == subscription.id

        return Button {
            selectedSubscriptionID = subscription.id
            loadArticles(for: subscription.id)
        } label: {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 3) {
                    Text(subscription.title.isEmpty ? subscription.url : subscription.title)
                        .foregroundStyle(.primary)
                    Text(subscription.url)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let ruleSource = subscription.ruleSource {
                        HStack(spacing: 6) {
                            Text("规则源")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.orange)
                            Text("排序 \(ruleSource.customOrder ?? 0)")
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                    }
                    if let lastUpdatedAt = subscription.lastUpdatedAt {
                        Text("更新于 \(lastUpdatedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    }
                }
                Spacer()
                if subscription.unreadCount > 0 {
                    Text("\(subscription.unreadCount)")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.red.opacity(0.16), in: Capsule())
                        .foregroundStyle(.red)
                }
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(XiangseStyle.readerAccent)
                }
            }
            .padding(.vertical, 3)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
        .listRowBackground(isSelected ? InkPaper.fieldFill : InkPaper.cardSurface)
        .accessibilityValue(isSelected ? "已选中" : "未选中")
        .accessibilityHint("双击查看该订阅的文章")
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                removeSubscription(subscription)
            } label: {
                Label("删除", systemImage: "trash")
            }
            Button {
                Task { await refresh(subscription) }
            } label: {
                Label("刷新", systemImage: "arrow.clockwise")
            }
        }
    }

    private func addOrRefreshSubscription(reportToSheet: Bool = false) async -> Bool {
        let trimmed = subscriptionURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), !trimmed.isEmpty else {
            let message = "请输入有效的 RSS/ATOM 地址。"
            if reportToSheet { importErrorMessage = message } else { errorMessage = message }
            return false
        }

        isLoading = true
        if reportToSheet { importErrorMessage = nil } else { errorMessage = nil }
        defer { isLoading = false }

        do {
            let loaded = try await LegadoRSSAdapter.load(from: url)
            feedInfo = loaded
            let title = subscriptionTitle.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? loaded.title
            let existing = subscriptions.first { $0.url == trimmed }
            let subscription = RSSSubscription(
                id: existing?.id ?? UUID().uuidString,
                title: title,
                url: trimmed,
                lastUpdatedAt: existing?.lastUpdatedAt,
                unreadCount: existing?.unreadCount ?? 0
            )
            let merged = try store.merge(feedInfo: loaded, subscription: subscription)
            selectedSubscriptionID = merged.subscription.id
            subscriptionURL = ""
            subscriptionTitle = ""
            errorMessage = nil
            importErrorMessage = nil
            reloadLocalData(selectedID: merged.subscription.id)
            return true
        } catch {
            feedInfo = nil
            if reportToSheet {
                importErrorMessage = error.localizedDescription
            } else {
                errorMessage = error.localizedDescription
            }
            return false
        }
    }

    private func addRuleSourceSubscription(_ json: String, reportToSheet: Bool = false) async -> Bool {
        guard !isLoading else { return false }
        isLoading = true
        if reportToSheet { importErrorMessage = nil } else { errorMessage = nil }
        defer { isLoading = false }

        do {
            let source = try decodeRuleSource(from: json)
            let loaded = try await rssRuleEngine.loadArticles(source: source)
            feedInfo = loaded.feedInfo
            let existing = subscriptions.first { $0.ruleSource?.sourceUrl == source.sourceUrl || $0.url == source.sourceUrl }
            let subscription = RSSSubscription(
                id: existing?.id ?? UUID().uuidString,
                title: source.sourceName.nonEmpty ?? loaded.feedInfo.title,
                url: source.sortUrl?.nonEmpty ?? source.sourceUrl,
                lastUpdatedAt: existing?.lastUpdatedAt,
                unreadCount: existing?.unreadCount ?? 0,
                ruleSource: source,
                nextPageURL: loaded.nextPageURL,
                currentPage: 1
            )
            let merged = try store.merge(feedInfo: loaded.feedInfo, subscription: subscription)
            errorMessage = nil
            importErrorMessage = nil
            reloadLocalData(selectedID: merged.subscription.id)
            return true
        } catch {
            feedInfo = nil
            if reportToSheet {
                importErrorMessage = error.localizedDescription
            } else {
                errorMessage = error.localizedDescription
            }
            return false
        }
    }

    private func refresh(_ subscription: RSSSubscription) async {
        if let ruleSource = subscription.ruleSource {
            await refreshRuleSource(subscription, ruleSource: ruleSource)
            return
        }
        guard let url = URL(string: subscription.url) else {
            errorMessage = "订阅地址无效：\(subscription.url)"
            return
        }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let loaded = try await LegadoRSSAdapter.load(from: url)
            feedInfo = loaded
            let merged = try store.merge(feedInfo: loaded, subscription: subscription)
            reloadLocalData(selectedID: merged.subscription.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func refreshRuleSource(_ subscription: RSSSubscription, ruleSource: LegadoRSSRuleSource) async {
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let loaded = try await rssRuleEngine.loadArticles(source: ruleSource)
            feedInfo = loaded.feedInfo
            var updatedSubscription = subscription
            updatedSubscription.nextPageURL = loaded.nextPageURL
            updatedSubscription.currentPage = 1
            let merged = try store.merge(feedInfo: loaded.feedInfo, subscription: updatedSubscription)
            reloadLocalData(selectedID: merged.subscription.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func loadNextRulePage(_ subscription: RSSSubscription) async {
        guard let ruleSource = subscription.ruleSource else { return }
        isLoading = true
        errorMessage = nil
        defer { isLoading = false }

        do {
            let nextPage = (subscription.currentPage ?? 1) + 1
            let loaded = try await rssRuleEngine.loadArticles(
                source: ruleSource,
                page: nextPage,
                startURL: subscription.nextPageURL
            )
            feedInfo = loaded.feedInfo
            var updatedSubscription = subscription
            updatedSubscription.currentPage = nextPage
            updatedSubscription.nextPageURL = loaded.nextPageURL
            let merged = try store.merge(feedInfo: loaded.feedInfo, subscription: updatedSubscription)
            reloadLocalData(selectedID: merged.subscription.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func removeSubscription(_ subscription: RSSSubscription) {
        guard store.removeSubscription(id: subscription.id) else {
            errorMessage = RSSSubscriptionStoreError.persistenceFailed(key: "rss.subscriptions").localizedDescription
            return
        }
        reloadLocalData(selectedID: selectedSubscriptionID == subscription.id ? nil : selectedSubscriptionID)
    }

    private func openArticle(_ article: RSSArticleRecord) async {
        if await !store.markReadOffMain(articleID: article.id) {
            errorMessage = RSSSubscriptionStoreError.persistenceFailed(key: "rss.articles").localizedDescription
        }
        var displayArticle = article
        if let subscription = subscriptions.first(where: { $0.id == article.subscriptionID }),
           let ruleSource = subscription.ruleSource,
           article.content?.nonEmpty == nil,
           ruleSource.ruleContent?.nonEmpty != nil {
            isLoadingArticleContent = true
            defer { isLoadingArticleContent = false }
            do {
                let content = try await rssRuleEngine.loadContent(article: article, source: ruleSource)
                if await !store.updateArticleContentOffMain(articleID: article.id, content: content) {
                    errorMessage = RSSSubscriptionStoreError.persistenceFailed(key: "rss.articles").localizedDescription
                }
                displayArticle.content = content
                displayArticle.read = true
            } catch {
                errorMessage = "RSS 正文加载失败：\(error.localizedDescription)"
            }
        }
        selectedArticle = displayArticle
        reloadLocalData(selectedID: article.subscriptionID)
    }

    private func decodeRuleSource(from text: String) throws -> LegadoRSSRuleSource {
        let data = Data(text.utf8)
        let decoder = JSONDecoder()
        if let source = try? decoder.decode(LegadoRSSRuleSource.self, from: data) {
            return source
        }
        if let sources = try? decoder.decode([LegadoRSSRuleSource].self, from: data),
           let first = sources.first {
            return first
        }
        throw LegadoRSSAdapterError.invalidFeed("无法识别 Legado RSS 规则源 JSON")
    }

    private func reloadLocalData(selectedID: String? = nil) {
        switch store.loadSubscriptionsResult() {
        case .success(let loaded):
            subscriptions = loaded
        case .failure(let error):
            subscriptions = []
            errorMessage = error.localizedDescription
        }
        let resolvedID = selectedID ?? selectedSubscriptionID ?? subscriptions.first?.id
        selectedSubscriptionID = resolvedID
        if let resolvedID {
            loadArticles(for: resolvedID)
        } else {
            articles = []
        }
    }

    private func loadArticles(for subscriptionID: String) {
        switch store.articlesResult(for: subscriptionID) {
        case .success(let loaded):
            articles = loaded
        case .failure(let error):
            articles = []
            errorMessage = error.localizedDescription
        }
    }

    private var selectedSubscription: RSSSubscription? {
        guard let selectedSubscriptionID else { return nil }
        return subscriptions.first { $0.id == selectedSubscriptionID }
    }

    private var subscriptionSections: [RSSSubscriptionSection] {
        let groups = Dictionary(grouping: subscriptions, by: \.displayGroup)
        return groups.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
            .map { key in
                RSSSubscriptionSection(id: key, subscriptions: groups[key] ?? [])
            }
    }

    private func infoRow(_ title: String, value: String) -> some View {
        HStack {
            Text(title)
            Spacer()
            Text(value)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

private struct LegadoRSSLoginSheet: View {
    @Environment(\.dismiss) private var dismiss
    let source: LegadoRSSRuleSource
    let service: LegadoAccessActionService
    let onAuthenticated: () -> Void

    @State private var rows: [LegadoLoginUIRow] = []
    @State private var values: [String: String] = [:]
    @State private var message: String?
    @State private var isSubmitting = false
    @State private var isActive = true

    private var bookSource: LegadoBookSource {
        source.loginBookSource
    }

    var body: some View {
        CompatibleNavigationRoot {
            if bookSource.isLoginUiV2() {
                LegadoLoginUiV2Form(source: bookSource, service: service, isCurrent: { isActive }, onClosed: {
                    guard isActive else { return }
                    isActive = false
                    onAuthenticated()
                    dismiss()
                })
                .navigationTitle(source.sourceName)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) { Button("关闭") { isActive = false; dismiss() } }
                }
            } else {
                legacyForm
            }
        }
        .onAppear {
            isActive = true
            guard !bookSource.isLoginUiV2() else { return }
            rows = service.loginRows(for: bookSource)
            values = service.storedLoginValues(for: bookSource)
        }
        .onDisappear { isActive = false }
    }

    private var legacyForm: some View {
        Form {
            if rows.isEmpty {
                Section {
                    Text("当前 RSS 规则源没有 loginUi 表单。")
                        .foregroundStyle(.secondary)
                    if let loginUrl = source.loginUrl?.nonEmpty {
                        Text(loginUrl)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
            } else {
                Section("登录信息") {
                    ForEach(rows.filter { $0.type.lowercased() != "button" }) { row in
                        inputField(for: row)
                    }
                }
                let buttonRows = rows.filter { $0.type.lowercased() == "button" }
                if !buttonRows.isEmpty {
                    Section("操作") {
                        ForEach(buttonRows) { row in
                            Button(row.name.isEmpty ? "执行" : row.name) {
                                runButton(row)
                            }
                        }
                    }
                }
            }
            if let message {
                Section("状态") {
                    Text(message)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .appSettingsSurface()
        .navigationTitle(source.sourceName)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) {
                Button("关闭") { dismiss() }
            }
            ToolbarItem(placement: .confirmationAction) {
                Button(isSubmitting ? "登录中" : "保存并登录") {
                    submitForm()
                }
                .disabled(isSubmitting || rows.filter { $0.type.lowercased() != "button" }.isEmpty)
            }
        }
    }

    @ViewBuilder
    private func inputField(for row: LegadoLoginUIRow) -> some View {
        let title = row.name.isEmpty ? "字段" : row.name
        if row.type.lowercased() == "password" {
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

    private func submitForm() {
        guard !isSubmitting else { return }
        isSubmitting = true
        message = nil
        // 与阅读器登录页一致：登录脚本可能含网络/验证等待，必须离开主线程，
        // 否则 startBrowserAwait 会退化为“外部打开 + 立即重请求”。
        let currentSource = bookSource
        let currentValues = values
        let currentService = service
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                try currentService.performLogin(source: currentSource, values: currentValues)
                DispatchQueue.main.async {
                    isSubmitting = false
                    onAuthenticated()
                    dismiss()
                }
            } catch {
                let failure = error
                DispatchQueue.main.async {
                    isSubmitting = false
                    message = "登录失败：\(failure.localizedDescription)"
                }
            }
        }
    }

    private func runButton(_ row: LegadoLoginUIRow) {
        let currentSource = bookSource
        let currentValues = values
        let currentService = service
        message = "执行中…"
        DispatchQueue.global(qos: .userInitiated).async {
            do {
                let url = try currentService.performLoginButtonAction(
                    source: currentSource,
                    row: row,
                    values: currentValues
                )
                DispatchQueue.main.async {
                    if let url {
                        #if canImport(UIKit)
                        UIApplication.shared.open(url)
                        #endif
                        message = "已打开：\(url.absoluteString)"
                    } else {
                        message = "操作已执行"
                    }
                }
            } catch {
                let failure = error
                DispatchQueue.main.async {
                    message = "操作失败：\(failure.localizedDescription)"
                }
            }
        }
    }
}

private extension String {
    var nonEmpty: String? {
        let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}
