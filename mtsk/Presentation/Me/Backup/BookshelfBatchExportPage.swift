//
//  BookshelfBatchExportPage.swift
//  mtsk
//
//  从「备份与同步」拆出的「书架批量导出」独立页。
//  仅在进入本页时加载书架清单，保留书目选择、全选/清空、失败重试、进度取消、权益检查与文件保存。
//

import SwiftUI
import UniformTypeIdentifiers

struct BookshelfBatchExportPage: View {
    @ObservedObject var viewModel: MeViewModel
    @AppStorage("bookshelf.batchExportFormat") private var batchExportFormatRaw = ReaderExportFormat.txt.rawValue
    @State private var exportSelectionExpanded = true
    @State private var bookshelfIndexDocument: BatchExportFileDocument?
    @State private var bookshelfArchiveDocument: BatchExportFileDocument?
    @State private var isBookshelfIndexExporterPresented = false
    @State private var isBookshelfArchiveExporterPresented = false
    @State private var exportPaywallFeature: PremiumFeature?
    @State private var localMessage: String?

    var body: some View {
        List {
            Section {
                Button {
                    Task {
                        do {
                            let artifact = try await viewModel.exportBookshelfIndexData()
                            bookshelfIndexDocument = BatchExportFileDocument(
                                data: artifact.data,
                                suggestedFilename: artifact.suggestedFilename
                            )
                            isBookshelfIndexExporterPresented = true
                        } catch {
                            handleExportError(error, prefix: String(localized: "书架清单导出失败"))
                        }
                    }
                } label: {
                    Label("导出书架清单 TXT", systemImage: "books.vertical")
                }
                .disabled(viewModel.isSyncingBackup)
                .accessibilityIdentifier("bookshelfBatchExport.indexTXT")
            } header: {
                Text("书架清单")
            } footer: {
                Text("将当前书架书名、作者、当前章节与更新时间导出为纯文本清单。")
            }

            Section {
                Picker("整本导出格式", selection: batchExportFormatBinding) {
                    ForEach(ReaderExportFormat.allCases) { format in
                        Text(format.title).tag(format)
                    }
                }
                .pickerStyle(.menu)

                DisclosureGroup(isExpanded: $exportSelectionExpanded) {
                    HStack {
                        Button("全选") { viewModel.selectAllBookshelfExportItems() }
                        Spacer()
                        Button("清空") { viewModel.clearBookshelfExportSelection() }
                        if !viewModel.bookshelfBatchExportFailures.isEmpty {
                            Spacer()
                            Button("选择失败项") { viewModel.selectFailedBookshelfExportItems() }
                        }
                    }
                    .buttonStyle(.borderless)

                    if viewModel.bookshelfExportItems.isEmpty {
                        Text("书架暂无可导出的在线书籍。")
                            .font(.footnote)
                            .foregroundStyle(Color.skin(.secondaryText))
                    } else {
                        ForEach(viewModel.bookshelfExportItems) { item in
                            bookshelfExportSelectionRow(for: item)
                        }
                    }
                } label: {
                    Text("选择书籍：\(viewModel.selectedBookshelfExportIDs.count) / \(viewModel.bookshelfExportItems.count)")
                }

                if viewModel.bookshelfBatchExportProgress.total > 0 {
                    VStack(alignment: .leading, spacing: AppSpacing.small) {
                        ProgressView(value: viewModel.bookshelfBatchExportProgress.fraction)
                        Text("正在导出 \(viewModel.bookshelfBatchExportProgress.current)/\(viewModel.bookshelfBatchExportProgress.total)：\(viewModel.bookshelfBatchExportProgress.title)")
                            .font(.caption)
                            .foregroundStyle(Color.skin(.secondaryText))
                        Button("取消批量导出") {
                            viewModel.cancelBookshelfBatchExport()
                        }
                        .disabled(viewModel.bookshelfBatchExportProgress.isCancelling)
                    }
                }

                if !viewModel.bookshelfBatchExportFailures.isEmpty {
                    DisclosureGroup("失败项 \(viewModel.bookshelfBatchExportFailures.count)") {
                        ForEach(viewModel.bookshelfBatchExportFailures) { failure in
                            VStack(alignment: .leading, spacing: 3) {
                                Text(failure.title)
                                Text(failure.message)
                                    .font(.caption)
                                    .foregroundStyle(Color.skin(.secondaryText))
                            }
                        }
                    }
                }

                Button {
                    Task {
                        do {
                            let artifact = try await viewModel.exportBookshelfArchiveData(format: batchExportFormat)
                            bookshelfArchiveDocument = BatchExportFileDocument(
                                data: artifact.data,
                                suggestedFilename: artifact.suggestedFilename
                            )
                            isBookshelfArchiveExporterPresented = true
                        } catch is CancellationError {
                            localMessage = String(localized: "批量导出已取消。")
                        } catch {
                            handleExportError(error, prefix: String(localized: "书架整本导出失败"))
                        }
                    }
                } label: {
                    Label("批量导出书架整本 ZIP", systemImage: "archivebox")
                }
                .disabled(viewModel.isSyncingBackup || viewModel.selectedBookshelfExportIDs.isEmpty)
                .accessibilityIdentifier("bookshelfBatchExport.archiveZIP")
            } header: {
                Text("整书打包导出")
            } footer: {
                Text("多选书架书籍逐本刷新目录并导出整本 TXT 或 EPUB，最终打包为 ZIP。导出中可取消，失败项会保留用于重试。")
            }
        }
        .appSettingsSurface()
        .tint(XiangseStyle.accent)
        .navigationTitle("书架批量导出")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            await viewModel.loadBookshelfExportItems()
        }
        .premiumPaywallSheet(feature: $exportPaywallFeature)
        .background(
            ZStack {
                Color.clear
                    .fileExporter(
                        isPresented: $isBookshelfIndexExporterPresented,
                        document: bookshelfIndexDocument,
                        contentType: .plainText,
                        defaultFilename: bookshelfIndexDocument?.suggestedFilename ?? "mtsk-bookshelf.txt"
                    ) { result in
                        switch result {
                        case .success:
                            localMessage = String(localized: "书架清单已导出。")
                        case .failure(let error):
                            localMessage = String(localized: "书架清单导出失败：\(error.localizedDescription)")
                        }
                        bookshelfIndexDocument = nil
                    }

                Color.clear
                    .fileExporter(
                        isPresented: $isBookshelfArchiveExporterPresented,
                        document: bookshelfArchiveDocument,
                        contentType: UTType(filenameExtension: "zip") ?? .data,
                        defaultFilename: bookshelfArchiveDocument?.suggestedFilename ?? "mtsk-bookshelf.zip"
                    ) { result in
                        switch result {
                        case .success:
                            localMessage = String(localized: "书架整本 ZIP 已导出。")
                        case .failure(let error):
                            localMessage = String(localized: "书架整本导出失败：\(error.localizedDescription)")
                        }
                        bookshelfArchiveDocument = nil
                    }
            }
        )
        .alert("提示", isPresented: Binding(
            get: { localMessage != nil || viewModel.actionMessage != nil },
            set: { newValue in
                if !newValue {
                    localMessage = nil
                    viewModel.dismissMessage()
                }
            }
        )) {
            Button("知道了", role: .cancel) {
                localMessage = nil
                viewModel.dismissMessage()
            }
        } message: {
            Text(localMessage ?? viewModel.actionMessage ?? "")
        }
        .overlay {
            if viewModel.isSyncingBackup {
                ProgressView("正在导出…")
                    .padding(AppSpacing.standard)
                    .appBlurBackground(in: RoundedRectangle(cornerRadius: 14))
            }
        }
        .pageLifecycleLog("BookshelfBatchExportPage") {
            "items=\(viewModel.bookshelfExportItems.count) selected=\(viewModel.selectedBookshelfExportIDs.count)"
        }
    }

    private var batchExportFormat: ReaderExportFormat {
        ReaderExportFormat(rawValue: batchExportFormatRaw) ?? .txt
    }

    private var batchExportFormatBinding: Binding<ReaderExportFormat> {
        Binding(
            get: { batchExportFormat },
            set: { batchExportFormatRaw = $0.rawValue }
        )
    }

    private func handleExportError(_ error: Error, prefix: String) {
        if let required = error as? PremiumRequiredError {
            exportPaywallFeature = required.feature
        } else {
            localMessage = String(localized: "\(prefix)：\(error.localizedDescription)")
        }
    }

    private func batchExportSubtitle(for item: BookshelfBatchExportItem) -> String {
        [
            item.author.trimmingCharacters(in: .whitespacesAndNewlines),
            item.chapterTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        ]
        .filter { !$0.isEmpty }
        .joined(separator: " · ")
    }

    private func bookshelfExportSelectionRow(for item: BookshelfBatchExportItem) -> some View {
        let isSelected = viewModel.selectedBookshelfExportIDs.contains(item.id)

        return Button {
            viewModel.setBookshelfExportSelection(bookID: item.id, selected: !isSelected)
        } label: {
            HStack(spacing: AppSpacing.compact) {
                AppSelectionCheckmark(isSelected: isSelected, style: .circle, size: 20)

                VStack(alignment: .leading, spacing: 3) {
                    Text(item.title)
                        .foregroundStyle(Color.skin(.primaryText))
                        .lineLimit(1)
                    Text(batchExportSubtitle(for: item))
                        .font(.caption)
                        .foregroundStyle(Color.skin(.secondaryText))
                        .lineLimit(1)
                }

                Spacer(minLength: 0)
            }
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(AppRowHighlightButtonStyle())
        .accessibilityValue(isSelected ? String(localized: "已选中") : String(localized: "未选中"))
        .accessibilityHint("双击切换是否导出这本书")
    }
}

private struct BatchExportFileDocument: FileDocument {
    static var readableContentTypes: [UTType] { [.plainText, .data] }

    let data: Data
    let suggestedFilename: String

    init(data: Data, suggestedFilename: String) {
        self.data = data
        self.suggestedFilename = suggestedFilename
    }

    init(configuration: ReadConfiguration) throws {
        data = configuration.file.regularFileContents ?? Data()
        suggestedFilename = configuration.file.filename ?? "export.bin"
    }

    func fileWrapper(configuration: WriteConfiguration) throws -> FileWrapper {
        FileWrapper(regularFileWithContents: data)
    }
}
