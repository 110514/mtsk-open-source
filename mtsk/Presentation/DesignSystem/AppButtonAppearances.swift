//
//  AppButtonAppearances.swift
//  mtsk
//
//  PR-T5：组件样式注册的试点（见 docs/THEME_STRUCTURE_PLAN.md）。
//
//  规则：
//  - 每个组件族一个外观协议，每种外观一个实现。经典、纸墨两套基础外观放在这里；
//    内置主题自己的外观放在以主题命名的文件里（如 DengxiaButtonAppearance.swift）。
//  - 组件族用哪套外观，只在 `…AppearanceKind.init(_:)` 里决定一次。switch 是穷举的：
//    以后加新的 AppSkinVariant，编译器会要求在每个组件族这里做出选择。
//  - 页面只用 `AppPrimaryButtonStyle()` / `AppSecondaryButtonStyle()`，不判断变体。
//
//  触控尺寸、文字折行由 appActionLabel 统一管理。
//

import SwiftUI

/// 主 / 次按钮的一套外观。
protocol AppButtonAppearance {
    associatedtype Primary: View
    associatedtype Secondary: View
    @ViewBuilder func primary(_ configuration: ButtonStyleConfiguration, reduceMotion: Bool) -> Primary
    @ViewBuilder func secondary(_ configuration: ButtonStyleConfiguration, reduceMotion: Bool) -> Secondary
}

/// 按钮组件族的外观选择。
enum AppButtonAppearanceKind: Equatable {
    case classic, ink, dengxia

    /// 每个布局变体用哪套按钮外观。
    init(_ variant: AppSkinVariant) {
        switch variant {
        case .classic: self = .classic
        // 夜阑没有单独设计按钮，沿用纸墨（与改动前 `isInk` 分支一致）。
        case .ink, .yelan: self = .ink
        case .dengxia: self = .dengxia
        }
    }

    static var active: AppButtonAppearanceKind { AppButtonAppearanceKind(AppSkinLayout.active.button) }
}

/// 经典（香色）：5pt 圆角（取 `AppRadius.button`），按压只变暗。
struct ClassicButtonAppearance: AppButtonAppearance {
    func primary(_ configuration: ButtonStyleConfiguration, reduceMotion: Bool) -> some View {
        configuration.label
            .appFont(size: 15, weight: .semibold)
            .foregroundStyle(.white)
            .appActionLabel(horizontalPadding: 18)
            .background(
                RoundedRectangle(cornerRadius: AppRadius.button, style: .continuous)
                    .fill(XiangseStyle.readerAccent)
            )
            .opacity(configuration.isPressed ? 0.35 : 1)
    }

    func secondary(_ configuration: ButtonStyleConfiguration, reduceMotion: Bool) -> some View {
        configuration.label
            .appFont(size: 15, weight: .medium)
            .foregroundStyle(XiangseStyle.accent)
            .appActionLabel(horizontalPadding: 18)
            .background(
                RoundedRectangle(cornerRadius: AppRadius.button, style: .continuous)
                    .fill(Color(.secondarySystemBackground))
            )
            .opacity(configuration.isPressed ? 0.35 : 1)
    }
}

/// 纸墨：朱砂渐变胶囊 + 同色柔光，按下轻微下沉。
struct InkButtonAppearance: AppButtonAppearance {
    func primary(_ configuration: ButtonStyleConfiguration, reduceMotion: Bool) -> some View {
        configuration.label
            .appFont(size: 15, weight: .semibold)
            .foregroundStyle(.white)
            .appActionLabel(horizontalPadding: 20)
            .background(
                Capsule(style: .continuous)
                    .fill(LinearGradient(colors: [InkPaper.accent.opacity(0.92), InkPaper.accent],
                                         startPoint: .top, endPoint: .bottom))
                    .shadow(color: InkPaper.accent.opacity(configuration.isPressed ? 0.15 : 0.32),
                            radius: configuration.isPressed ? 3 : 8, x: 0, y: configuration.isPressed ? 1 : 4)
            )
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.7), value: configuration.isPressed)
    }

    func secondary(_ configuration: ButtonStyleConfiguration, reduceMotion: Bool) -> some View {
        configuration.label
            .appFont(size: 15, weight: .semibold)
            .foregroundStyle(InkPaper.accent)
            .appActionLabel(horizontalPadding: 20)
            .background(Capsule(style: .continuous).fill(InkPaper.accentSoft))
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1)
            .animation(reduceMotion ? nil : .spring(response: 0.3, dampingFraction: 0.7), value: configuration.isPressed)
    }
}
