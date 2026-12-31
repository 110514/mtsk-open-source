import SwiftUI

/// 书源管理页原生导航栏标题：显示标题与当前筛选范围内的计数。
struct SiteManagerNavigationTitle: View {
    static let backButtonAccessibilityIdentifier = "source.manager.back.button"

    let totalCount: Int
    let enabledCount: Int

    var body: some View {
        VStack(spacing: 1) {
            Text("书源管理")
                .font(AppTypography.topBarTitle)
                .foregroundStyle(InkPaper.primaryStyle)
            Text("共 \(totalCount) 个 · 已启用 \(enabledCount)")
                .appFont(size: 11)
                .foregroundStyle(InkPaper.tertiaryStyle)
                .monospacedDigit()
        }
        .lineLimit(1)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("书源管理 (\(totalCount))")
        .accessibilityValue("已启用 \(enabledCount)")
        .accessibilityAddTraits(.isHeader)
    }
}

/// 书源导入四项动作内容（顶栏原生 `Menu` 与空态 `confirmationDialog` 共用，避免重复维护）。
struct SiteManagerImportMenuContent: View {
    let onScanQRCode: () -> Void
    let onClipboardImport: () -> Void
    let onURLImport: () -> Void
    let onLocalFileImport: () -> Void

    var body: some View {
        Button(action: onScanQRCode) {
            Label("扫码导入书源", systemImage: "qrcode.viewfinder")
        }
        Button(action: onClipboardImport) {
            Label("从剪贴板一键导入", systemImage: "doc.on.clipboard")
        }
        Button(action: onURLImport) {
            Label("从 URL 导入", systemImage: "link")
        }
        Button(action: onLocalFileImport) {
            Label("从本地文件选择", systemImage: "folder")
        }
    }
}

/// 书源管理页原生导航栏导入菜单（紧贴按钮下方展开，不遮挡同行其余按钮）。
struct SiteManagerImportToolbarButton: View {
    let onScanQRCode: () -> Void
    let onClipboardImport: () -> Void
    let onURLImport: () -> Void
    let onLocalFileImport: () -> Void

    var body: some View {
        Menu {
            SiteManagerImportMenuContent(
                onScanQRCode: onScanQRCode,
                onClipboardImport: onClipboardImport,
                onURLImport: onURLImport,
                onLocalFileImport: onLocalFileImport
            )
        } label: {
            Image(systemName: "square.and.arrow.down")
        }
        .accessibilityLabel("导入书源")
        .accessibilityIdentifier("source.import.button")
    }
}
