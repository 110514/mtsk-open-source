import SwiftUI
import CoreImage.CIFilterBuiltins
#if canImport(UIKit)
import UIKit
#endif

struct LANReadingSheet: View {
    @ObservedObject private var service: LANReadingService
    private let premiumGate: PremiumGate
    @Environment(\.dismiss) private var dismiss
    @State private var copied = false
    @State private var previousIdleTimer: Bool?
    @State private var hostInput = ""
    @State private var portInput = ""
    @State private var alertMessage: String?
    @State private var refreshHint: String?
    @State private var refreshHintToken = UUID()
    @State private var paywallFeature: PremiumFeature?
    @State private var entitlementTask: Task<Void, Never>?
    private static let qrContext = CIContext()

    @MainActor
    init(container: DependencyContainer) {
        _service = ObservedObject(wrappedValue: container.lanReadingService)
        self.premiumGate = container.premiumGate
    }

    private var destructiveText: Color {
        AppSkinLayout.active.listSurface.isInk ? InkPaper.danger : .red
    }

    private var shareBinding: Binding<Bool> {
        Binding(get: { service.isSharing }, set: { enabled in
            if enabled {
                requestStartSharing()
            } else {
                entitlementTask?.cancel()
                entitlementTask = nil
                service.setSharingEnabled(false)
            }
        })
    }

    var body: some View {
        CompatibleNavigationRoot {
            VStack(spacing: 0) {
                AppChromeBar(
                    title: "局域网阅读",
                    leading: { Color.clear.frame(width: 56, height: AppControlMetrics.minimumTouchTarget) },
                    trailing: {
                        Button("完成") { close() }
                            .buttonStyle(AppPressableButtonStyle())
                            .appChromeFont(size: 16, weight: .medium)
                            .foregroundStyle(XiangseStyle.accent)
                            .frame(width: 56, alignment: .trailing)
                            .frame(minHeight: AppControlMetrics.minimumTouchTarget, alignment: .trailing)
                            .accessibilityIdentifier("lanReading.done")
                    }
                )
                content
            }
            .appCanvasBackgroundCompat(InkPaper.groupedCanvas)
            .tint(XiangseStyle.accent)
            .overlay(alignment: .top) {
                if let hint = refreshHint {
                    Text(hint)
                        .appFont(size: 12, weight: .medium)
                        .foregroundStyle(.white)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 9)
                        .background(RoundedRectangle(cornerRadius: 12).fill(AppPalette.hudBackground))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(Color.white.opacity(0.16), lineWidth: 0.5))
                        .padding(.horizontal, 32)
                        .padding(.top, 92)
                        .transition(.opacity)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("lanReading.refreshHint")
                }
            }
            .animation(.easeInOut(duration: 0.2), value: refreshHint)
            .hidesNavigationBarCompat(isNavigationRoot: true)
        }
        .task {
            if !premiumGate.allows(.lanReading) {
                service.stop()
                dismiss()
                return
            }
            if service.isSharing { setScreenAwake(true) }
            await service.prepare()
            syncConnectionInputs()
        }
        .onDisappear {
            entitlementTask?.cancel()
            entitlementTask = nil
            restoreIdleTimer()
        }
        .onReceive(premiumGate.accessChanges(for: .lanReading)) { allowed in
            guard !allowed else { return }
            service.stop()
            dismiss()
        }
        .premiumPaywallSheet(feature: $paywallFeature) { unlocked in
            if unlocked == .lanReading {
                service.setSharingEnabled(true)
            }
        }
        .onChangeCompat(of: service.isSharing) { sharing in
            if sharing { setScreenAwake(true) }
            else { restoreIdleTimer(); copied = false }
        }
        .onChangeCompat(of: service.serverState) { state in
            if case .failed(let message) = state { alertMessage = message }
        }
        .onChangeCompat(of: service.errorMessage) { message in
            if let message, !message.isEmpty { alertMessage = message }
        }
        .alert("局域网阅读", isPresented: Binding(get: { alertMessage != nil }, set: { if !$0 { alertMessage = nil } })) {
            Button("知道了", role: .cancel) { alertMessage = nil }
        } message: {
            Text(alertMessage ?? "")
        }
    }

    private var content: some View {
        List {
            serviceSwitchSection.inkListRowSurface()
            connectionSection.inkListRowSurface()
            if let message = service.errorMessage, !message.isEmpty {
                Section {
                    Text(message).appFont(size: 14).foregroundStyle(destructiveText)
                }
                .inkListRowSurface()
            }
            sharedScopeSection.inkListRowSurface()
            if service.isSharing {
                visitsSection.inkListRowSurface()
            }
            connectionSettingsSection.inkListRowSurface()
        }
        .listStyle(.insetGrouped)
        .appSettingsSurface()
    }

    private var serviceSwitchSection: some View {
        Section {
            HStack(spacing: 12) {
                Image(systemName: service.isSharing ? "wifi" : "wifi.slash")
                    .font(.system(size: 19))
                    .foregroundStyle(service.isSharing ? Color.green : InkPaper.secondaryText)
                    .frame(width: 26)
                VStack(alignment: .leading, spacing: 2) {
                    Text("局域网服务").appFont(size: 15, weight: .medium)
                    Text(service.isSharing ? "已开启 · 同一 Wi‑Fi 可直接访问" : "已关闭 · 打开后开始共享所选书架")
                        .appFont(size: 12).foregroundStyle(InkPaper.secondaryText)
                }
                Spacer(minLength: 0)
                Toggle("局域网阅读", isOn: shareBinding)
                    .labelsHidden()
                    .disabled(service.loading)
                    .accessibilityLabel("开启或关闭局域网阅读")
                    .accessibilityIdentifier("lanReading.enabled")
            }
            .padding(.vertical, 2)
        } footer: {
            Text("首次打开默认关闭。开启后退出本页或切到后台会继续服务，后台期间会向系统申请短暂保活时间；系统挂起期间访问会暂时中断，退出 App 时自动关闭服务。")
                .foregroundStyle(InkPaper.secondaryText)
        }
    }

    @ViewBuilder private var connectionSection: some View {
        Section {
            if service.isSharing {
                switch service.serverState {
                case .running(_, let url):
                    VStack(spacing: 14) {
                        statusHeader
                        if let image = qrImage(url) {
                            Image(uiImage: image)
                                .interpolation(.none)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 154, height: 154)
                                .padding(10)
                                .background(Color.white)
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(InkPaper.separator, lineWidth: 0.6))
                                .accessibilityLabel("连接地址二维码")
                                .accessibilityHint("电脑浏览器扫码，或点按下方地址复制")
                        }
                        Button { copyAddress(url) } label: {
                            VStack(spacing: 6) {
                                Text(url)
                                    .font(.system(size: 16, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(XiangseStyle.accent)
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: .infinity)
                                Label(copied ? "已复制地址" : "轻点地址复制", systemImage: copied ? "checkmark.circle.fill" : "doc.on.doc")
                                    .appFont(size: 13, weight: .medium)
                                    .foregroundStyle(copied ? .green : XiangseStyle.accent)
                            }
                            .padding(13)
                            .frame(maxWidth: .infinity)
                            .background(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .fill(InkPaper.fieldFill)
                                    .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous)
                                        .strokeBorder(InkPaper.separator, lineWidth: 0.6))
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("局域网地址 \(url)，轻点复制")
                        .accessibilityIdentifier("lanReading.address")
                        if let notice = service.serviceNotice {
                            Label(notice, systemImage: "info.circle")
                                .appFont(size: 12)
                                .foregroundStyle(.orange)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        Text("电脑与手机需连接同一 Wi‑Fi，在浏览器打开上面的地址即可直接进入书架。局域网内任何能打开该地址的设备都可以访问并保存进度，请仅在可信的私人 Wi‑Fi 使用；普通 HTTP 连接未加密，共享会保持到你手动关闭或退出 App。")
                            .appFont(size: 12)
                            .foregroundStyle(InkPaper.secondaryText)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .padding(.vertical, 4)
                default:
                    HStack(spacing: 10) {
                        ProgressView().controlSize(.small)
                        Text("正在启动局域网服务…").appFont(size: 14).foregroundStyle(InkPaper.secondaryText)
                    }
                    .padding(.vertical, 6)
                }
            } else if case .failed = service.serverState {
                VStack(alignment: .leading, spacing: 10) {
                    Label("未能开启共享", systemImage: "wifi.exclamationmark")
                        .appChromeFont(size: 16, weight: .semibold).foregroundStyle(destructiveText)
                    Text("请检查上方「局域网服务」开关、地址与端口设置，或查看下方提示。")
                        .appFont(size: 13).foregroundStyle(InkPaper.secondaryText)
                    Button("重新开启") { requestStartSharing() }
                        .buttonStyle(.borderedProminent)
                }
                .padding(.vertical, 6)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Label("共享已关闭", systemImage: "wifi.slash")
                        .appChromeFont(size: 16, weight: .semibold).foregroundStyle(InkPaper.secondaryText)
                    Text("打开上方「局域网服务」开关即可按勾选的书架开始共享。")
                        .appFont(size: 13).foregroundStyle(InkPaper.secondaryText)
                }
                .padding(.vertical, 6)
            }
        }
    }

    private var statusHeader: some View {
        HStack(spacing: 10) {
            Image(systemName: "wifi").font(.system(size: 20)).foregroundStyle(.green)
            VStack(alignment: .leading, spacing: 2) {
                Text("局域网服务已就绪").appFont(size: 15, weight: .semibold)
                Text("正在共享 \(service.selectedShelfIDs.count) 个书架 · \(service.sharedCount) 本").appFont(size: 12).foregroundStyle(InkPaper.secondaryText)
            }
            Spacer(minLength: 0)
        }
    }

    private var sharedScopeSection: some View {
        Section {
            if service.shareShelves.isEmpty {
                Text(service.loading ? "正在读取书架…" : "书架暂无可共享的分组。")
                    .appFont(size: 14).foregroundStyle(InkPaper.secondaryText)
            } else {
                ForEach(service.shareShelves) { shelf in
                    let selected = service.selectedShelfIDs.contains(shelf.id)
                    Button { toggleShelf(shelf) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 21))
                                .foregroundStyle(selected ? XiangseStyle.accent : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(shelf.name).appFont(size: 15, weight: .medium)
                                    .foregroundStyle(InkPaper.primaryText).lineLimit(1)
                                Text(shelf.count > 0 ? "\(shelf.count) 本可在网页阅读" : "暂无可共享的书籍")
                                    .appFont(size: 12).foregroundStyle(InkPaper.secondaryText)
                            }
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                        .padding(.vertical, 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(shelf.name)，\(selected ? "已勾选" : "未勾选")")
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            if let saved = service.lastSaved {
                Text("上次保存阅读进度：\(saved.formatted(date: .omitted, time: .shortened))")
                    .appFont(size: 12).foregroundStyle(InkPaper.secondaryText)
            }
        } header: {
            Text("共享内容").foregroundStyle(InkPaper.secondaryText)
        } footer: {
            Text("勾选要共享的书架，只共享其中支持网页阅读的本地 TXT、文字重排 EPUB 与在线文字小说；固定版式、漫画与 PDF 暂不开放。书架跟随手机端分组设置；首次打开默认全选，修改后会记住你的选择。运行中修改时，请让其他设备刷新页面。")
                .foregroundStyle(InkPaper.secondaryText)
        }
    }

    private func toggleShelf(_ shelf: LANShareShelf) {
        let wasSharing = service.isSharing
        if let error = service.setShelf(shelf.id, enabled: !service.selectedShelfIDs.contains(shelf.id)) {
            alertMessage = error
            return
        }
        if wasSharing { showRefreshHint("共享书架已更新，请在其他设备上刷新页面") }
    }

    private var visitsSection: some View {
        Section {
            if service.visits.isEmpty {
                HStack(spacing: 10) {
                    Image(systemName: "laptopcomputer.and.iphone").foregroundStyle(InkPaper.secondaryText)
                    Text("还没有设备访问，打开上方地址即可直接进入书架")
                        .appFont(size: 14).foregroundStyle(InkPaper.secondaryText)
                }
                .padding(.vertical, 2)
            } else {
                ForEach(service.visits) { visit in
                    HStack(spacing: 12) {
                        Image(systemName: "laptopcomputer").foregroundStyle(XiangseStyle.accent)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(visit.name).appFont(size: 15, weight: .medium)
                            Text("最近访问 \(visit.lastSeen.formatted(date: .omitted, time: .shortened))" + (visit.saves > 0 ? " · 保存进度 \(visit.saves) 次" : ""))
                                .appFont(size: 12).foregroundStyle(InkPaper.secondaryText)
                        }
                        Spacer(minLength: 0)
                    }
                }
            }
        } header: {
            Text("访问记录").foregroundStyle(InkPaper.secondaryText)
        } footer: {
            Text("同一 Wi‑Fi 下任何能打开上方地址的设备都可以直接访问书架并保存进度，无需手机确认。局域网内请仅在自己信任的网络使用；共享会保持到你手动关闭或退出 App。")
                .foregroundStyle(InkPaper.secondaryText)
        }
    }

    private var connectionSettingsSection: some View {
        Section {
            connectionField("局域网地址", placeholder: "自动选择", text: $hostInput,
                keyboard: .numbersAndPunctuation, identifier: "lanReading.hostField")
            connectionField("端口", placeholder: String(LANReadingService.defaultPort), text: $portInput,
                keyboard: .numberPad, identifier: "lanReading.portField")
            if !service.addresses.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text("本机当前可用地址").appFont(size: 12).foregroundStyle(InkPaper.secondaryText)
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            ForEach(service.addresses, id: \.self) { address in
                                Button {
                                    hostInput = address
                                } label: {
                                    Text(address)
                                        .font(.system(size: 13, weight: .medium, design: .monospaced))
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 6)
                                        .background(Capsule().fill(hostInput == address ? XiangseStyle.accent.opacity(0.14) : InkPaper.fieldFill))
                                        .overlay(Capsule().strokeBorder(hostInput == address ? XiangseStyle.accent : Color.clear, lineWidth: 1))
                                        .foregroundStyle(hostInput == address ? XiangseStyle.accent : InkPaper.primaryText)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.vertical, 3)
                        .padding(.horizontal, 1)
                    }
                }
            }
            HStack(spacing: 12) {
                Button("应用并重启") { applyConnection() }
                    .buttonStyle(.borderedProminent)
                    .disabled(service.loading)
                    .accessibilityIdentifier("lanReading.applyConnection")
                Button("恢复自动") { resetConnectionToAuto() }
                .buttonStyle(.bordered)
                .disabled(service.loading || (service.customHost == nil && service.customPort == nil))
            }
            .padding(.vertical, 2)
        } header: {
            Text("地址与端口").foregroundStyle(InkPaper.secondaryText)
        } footer: {
            Text("地址需为本机当前局域网接口，端口范围为 1024–65535，留空表示自动。手动指定的地址或端口不可用时会提示原因，不会悄悄换端口；自动模式下默认使用 \(LANReadingService.defaultPort)，被占用时会改用可用端口并在上方说明。")
                .foregroundStyle(InkPaper.secondaryText)
        }
    }

    private func connectionField(_ label: String, placeholder: String, text: Binding<String>,
                                 keyboard: UIKeyboardType, identifier: String) -> some View {
        HStack(spacing: 10) {
            Text(label).appFont(size: 14).foregroundStyle(InkPaper.secondaryText).frame(width: 82, alignment: .leading)
            TextField(placeholder, text: text)
                .font(.system(size: 15, design: .monospaced))
                .keyboardType(keyboard)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .accessibilityIdentifier(identifier)
        }
    }

    private func applyConnection() {
        let wasSharing = service.isSharing
        if let error = service.applyConnection(host: hostInput, portText: portInput) {
            alertMessage = error
            return
        }
        finishConnectionChange(wasSharing: wasSharing,
            hint: "地址或端口已更新，请在其他设备上刷新页面或使用新地址访问")
    }

    private func resetConnectionToAuto() {
        let wasSharing = service.isSharing
        service.resetConnection()
        finishConnectionChange(wasSharing: wasSharing,
            hint: "已恢复自动地址和端口，请在其他设备上刷新页面或使用新地址访问")
    }

    private func finishConnectionChange(wasSharing: Bool, hint: String) {
        syncConnectionInputs()
        if wasSharing { showRefreshHint(hint) } else { alertMessage = nil }
    }

    private func showRefreshHint(_ text: String) {
        let token = UUID()
        refreshHintToken = token
        refreshHint = text
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_400_000_000)
            if refreshHintToken == token { refreshHint = nil }
        }
    }

    private func syncConnectionInputs() {
        hostInput = service.preferredHost
        portInput = String(service.preferredPort)
    }

    private func copyAddress(_ url: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = url
        UIAccessibility.post(notification: .announcement, argument: "已复制局域网地址")
        #endif
        copied = true
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 1_800_000_000)
            copied = false
        }
    }

    private func requestStartSharing() {
        entitlementTask?.cancel()
        if premiumGate.allows(.lanReading) {
            service.setSharingEnabled(true)
            return
        }
        if premiumGate.resolvedAccess(to: .lanReading) == false {
            paywallFeature = .lanReading
            return
        }
        entitlementTask = Task { @MainActor in
            defer { entitlementTask = nil }
            do {
                try await premiumGate.requireResolved(.lanReading)
                service.setSharingEnabled(true)
            } catch is CancellationError {
                return
            } catch let required as PremiumRequiredError {
                paywallFeature = required.feature
            } catch {
                alertMessage = error.localizedDescription
            }
        }
    }

    private func close() {
        dismiss()
    }

    private func setScreenAwake(_ awake: Bool) {
        #if canImport(UIKit)
        if awake {
            if previousIdleTimer == nil { previousIdleTimer = UIApplication.shared.isIdleTimerDisabled }
            UIApplication.shared.isIdleTimerDisabled = true
        } else { restoreIdleTimer() }
        #endif
    }

    private func restoreIdleTimer() {
        #if canImport(UIKit)
        if let previous = previousIdleTimer {
            UIApplication.shared.isIdleTimerDisabled = previous
            previousIdleTimer = nil
        }
        #endif
    }

    private func qrImage(_ value: String) -> UIImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(value.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        guard let cg = Self.qrContext.createCGImage(output, from: output.extent) else { return nil }
        return UIImage(cgImage: cg)
    }
}
