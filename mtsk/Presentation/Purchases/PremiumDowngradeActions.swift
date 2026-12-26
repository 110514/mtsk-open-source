//
//  PremiumDowngradeActions.swift
//  mtsk
//
//  失去 Pro 时的界面回退：导入的主题换回基础皮肤、导入的正文字体换回系统字体。
//  只改「正在用哪个」，导入的文件都保留。
//

import Foundation

@MainActor
enum PremiumDowngradeActions {
    static let readerFontKey = "tr_fontName"

    static func register(
        on gate: PremiumGate,
        skinStore: AppSkinStore,
        fontLibrary: ReaderAppearanceLibrary? = nil,
        ttsProfiles: TTSProfileStore? = nil,
        onStopLANReading: (() -> Void)? = nil,
        defaults: UserDefaults = .standard,
        notifications: NotificationCenter = .default
    ) {
        let fontLibrary = fontLibrary ?? .shared
        // 字体选择器的列表取决于是否解锁：权益一变就让它们重新取一次。
        gate.onChange { [weak fontLibrary] in
            fontLibrary?.objectWillChange.send()
        }
        gate.onDowngrade { [weak skinStore, weak ttsProfiles] locked in
            if locked.contains(.themeImport) {
                skinStore?.revertInstalledThemeAfterDowngrade()
            }
            skinStore?.revertPremiumBuiltinThemeAfterDowngrade(locked: locked)
            if locked.contains(.customFonts) {
                revertImportedReaderFont(
                    importedNames: Set(fontLibrary.fonts.map(\.postScriptName)),
                    defaults: defaults,
                    notifications: notifications
                )
            }
            if locked.contains(.customThirdPartyTTS) {
                (ttsProfiles ?? .shared).revertLockedProfileAfterDowngrade()
            }
            if locked.contains(.lanReading) {
                onStopLANReading?()
            }
        }
    }

    /// 当前正文字体是导入的字体时改回系统字体，并通知阅读设置刷新。返回是否改动。
    @discardableResult
    static func revertImportedReaderFont(
        importedNames: Set<String>,
        defaults: UserDefaults,
        notifications: NotificationCenter
    ) -> Bool {
        guard let current = defaults.string(forKey: readerFontKey), importedNames.contains(current) else {
            return false
        }
        defaults.set("", forKey: readerFontKey)
        notifications.post(name: .readerFontDidChange, object: nil, userInfo: ["fontName": ""])
        return true
    }
}
