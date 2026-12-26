import SwiftUI

struct ReaderExportScopeSheet: View {
    let onSelect: (_ currentOnly: Bool) -> Void
    let onCancel: () -> Void

    var body: some View {
        if #available(iOS 16.0, *) {
            scopeContent.presentationDetents([.medium, .large])
        } else {
            scopeContent
        }
    }

    private var scopeContent: some View {
        CompatibleNavigationRoot {
            List {
                Button("导出当前章节") { onSelect(true) }
                Button("导出整本书") { onSelect(false) }
            }
            .appSettingsSurface()
            .navigationTitle("导出范围")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
            }
        }
    }
}

struct ReaderExportRecoverySheet: View {
    let batch: BookExportPreparation.Batch
    let onRetry: () -> Void
    let onExportPartial: () -> Void
    let onCancel: () -> Void

    var body: some View {
        CompatibleNavigationRoot {
            List {
                Section {
                    Text("已准备 \(batch.readyCount) / \(batch.total) 章，有 \(batch.failures.count) 章未能读取。")
                    Button("重试失败章节", action: onRetry)
                        .accessibilityIdentifier("reader.export.retryFailed")
                    if batch.readyCount > 0 {
                        Button("导出已成功章节", action: onExportPartial)
                            .accessibilityIdentifier("reader.export.partial")
                        Text("部分导出会省略下列章节，并在文件名标记「部分导出」。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                }
                Section("未导出的章节") {
                    ForEach(batch.failures) { failure in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(failure.title.isEmpty ? String(localized: "第 \(failure.index + 1) 项") : failure.title)
                            Text(failure.message).font(.footnote).foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .appSettingsSurface()
            .navigationTitle("整本导出未完成")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消", action: onCancel)
                }
            }
        }
    }
}
