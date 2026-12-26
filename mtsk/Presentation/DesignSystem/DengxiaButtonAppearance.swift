//
//  DengxiaButtonAppearance.swift
//  mtsk
//
//  灯下主题的按钮外观（PR-T5 自 AppButtons.swift 搬出，取值不变）。
//

import SwiftUI

/// 灯下：平涂陶土色圆角矩形，无渐变、无光晕；次按钮是发丝描边的墨色字。按下变淡。
struct DengxiaButtonAppearance: AppButtonAppearance {
    func primary(_ configuration: ButtonStyleConfiguration, reduceMotion: Bool) -> some View {
        configuration.label
            .appFont(size: 15, weight: .medium)
            .foregroundStyle(.white)
            .appActionLabel(horizontalPadding: 20)
            .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(InkPaper.accent))
            .opacity(configuration.isPressed ? 0.6 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: configuration.isPressed)
    }

    func secondary(_ configuration: ButtonStyleConfiguration, reduceMotion: Bool) -> some View {
        configuration.label
            .appFont(size: 15, weight: .medium)
            .foregroundStyle(InkPaper.ink)
            .appActionLabel(horizontalPadding: 20)
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(InkPaper.outline, lineWidth: 0.75))
            .opacity(configuration.isPressed ? 0.55 : 1)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: configuration.isPressed)
    }
}
