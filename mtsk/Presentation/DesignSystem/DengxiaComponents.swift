import SwiftUI
import UIKit

// 灯下的共用画面部件：山水底、布面书、封面大卡、封面格。

extension Color {
    /// 0xRRGGBB 色值。
    init(dengxiaHex hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB, red: Double((hex >> 16) & 0xFF) / 255, green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255, opacity: opacity)
    }
}

extension Dengxia {
    /// 封面大卡上的小标题色（暖金）。
    static let kicker = Color(dengxiaHex: 0xF1C38E)
    /// 链接文字色（比强调色深一档，浅底上够对比度）。
    static let link = Color(dengxiaHex: 0xB4532A)
}

// MARK: - 山水底

/// 整页底：一整张生成的宣纸（可带远山），固定不随内容滚动。深色模式只留极淡的纹理。
/// 传入 `fixedSize` 时不套 `GeometryReader` 与 `.ignoresSafeArea()`，供无悬浮栏发现页滑入层安全复用。
struct DengxiaBackdrop: View {
    @Environment(\.colorScheme) private var colorScheme
    var opacity: Double = 1
    var fixedSize: CGSize? = nil

    var body: some View {
        Group {
            if let fixedSize {
                canvas(size: fixedSize)
            } else {
                GeometryReader { proxy in
                    canvas(size: proxy.size)
                }
                .ignoresSafeArea()
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func canvas(size: CGSize) -> some View {
        ZStack {
            InkPaper.canvas
            Image("DengxiaLandscape")
                .resizable()
                .scaledToFill()
                .frame(width: size.width, height: size.height, alignment: .bottom)
                .clipped()
                .opacity(colorScheme == .dark ? 0.08 : opacity)
                .blendMode(colorScheme == .dark ? .screen : .normal)
        }
    }
}

// MARK: - 布面书

/// 没有封面的书：按书名稳定取一种低饱和布面色，竖排系统字体书名、细框线、底部一个陶土小点。
/// 同一本书永远同一个颜色。
struct DengxiaClothCover: View {
    let title: String?
    var author: String? = nil
    let width: CGFloat
    let height: CGFloat
    var cornerRadius: CGFloat = 6
    var horizontalTitle = false

    /// (布面色, 字色)
    static let cloths: [(UInt32, UInt32)] = [
        (0x3F5D55, 0xF3EEE2), (0x7A4A3A, 0xF5EBE2), (0x3E4A63, 0xECEEF3), (0xC9BDA4, 0x2F2A23),
        (0x4D5B45, 0xEEF0E6), (0x6B5A7A, 0xF1ECF3), (0x8C6A43, 0xF7EFE3), (0x2F3B3A, 0xE6E2D8),
        (0xA45A47, 0xF8EEE6), (0x56707E, 0xEEF2F4),
    ]

    /// 竖排书名的字号和字数：书名区是封面顶部 18% 以下、底部作者区以上；
    /// 默认字号放不下时先缩字（不小于 9pt），还放不下才截字。
    static func titleLayout(count: Int, height: CGFloat, unit: CGFloat) -> (glyph: CGFloat, count: Int) {
        let room: CGFloat = height - unit * 0.18 - unit * 0.36
        let preferred: CGFloat = unit * 0.15
        let perGlyph: CGFloat = 1.42
        let needed: CGFloat = CGFloat(max(count, 1)) * perGlyph
        let glyph: CGFloat = max(9, min(preferred, room / needed))
        let capacity = Int(room / (glyph * perGlyph))
        return (glyph, max(1, min(count, capacity)))
    }

    static func cloth(for title: String?) -> (UInt32, UInt32) {
        let seed = (title ?? "").unicodeScalars.reduce(7) { ($0 &* 31 &+ Int($1.value)) & 0x7FFFFFFF }
        return cloths[seed % cloths.count]
    }

    var body: some View {
        let pair = Self.cloth(for: title)
        let ink = Color(dengxiaHex: pair.1)
        let unit = min(width, height / 1.4)
        let name = (title ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        ZStack(alignment: .top) {
            Color(dengxiaHex: pair.0)
            // 书脊折痕。
            HStack(spacing: 0) {
                Color.black.opacity(0.12).frame(width: max(3, unit * 0.04))
                Spacer(minLength: 0)
            }
            RoundedRectangle(cornerRadius: max(1, unit * 0.02), style: .continuous)
                .strokeBorder(ink.opacity(0.35), lineWidth: 0.5)
                .padding(.vertical, unit * 0.07)
                .padding(.leading, unit * 0.1)
                .padding(.trailing, unit * 0.07)
            if !name.isEmpty, horizontalTitle {
                Text(name)
                    .dengxiaChromeTitle(size: max(9, unit * 0.15), bold: true)
                    .foregroundStyle(ink)
                    .lineLimit(3)
                    .minimumScaleFactor(0.74)
                    .multilineTextAlignment(.center)
                    .padding(.leading, unit * 0.15)
                    .padding(.trailing, unit * 0.12)
                    .frame(width: width, height: height * 0.87)
            } else if !name.isEmpty {
                // 竖排书名：放不下先缩字，再放不下才截字（下面留给作者和小点）。
                let layout = Self.titleLayout(count: name.count, height: height, unit: unit)
                let glyph = layout.glyph
                let fits = layout.count
                VStack(spacing: glyph * 0.02) {
                    ForEach(Array(name.prefix(fits).enumerated()), id: \.offset) { _, ch in
                        Text(String(ch))
                    }
                }
                .dengxiaChromeTitle(size: glyph, bold: true)
                .foregroundStyle(ink)
                .lineLimit(1)
                .padding(.top, unit * 0.18)
            }
            VStack(spacing: unit * 0.04) {
                Spacer(minLength: 0)
                if let author, !author.isEmpty, unit >= 90 {
                    Text("\(author)　著").dengxiaChromeTitle(size: unit * 0.065)
                        .foregroundStyle(ink.opacity(0.8)).lineLimit(1)
                }
                if !horizontalTitle {
                    Circle().fill(InkPaper.accent).frame(width: max(3, unit * 0.03), height: max(3, unit * 0.03))
                }
            }
            .padding(.bottom, unit * 0.08)
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(name.isEmpty ? String(localized: "封面") : String(localized: "\(name) 封面"))
    }
}

// MARK: - 封面

/// 灯下的书封：完整彩色封面，圆角 + 柔和投影；没有封面时是布面书。
struct DengxiaCover: View {
    let sourceID: String
    var coverURL: String?
    var localPath: String? = nil
    let title: String?
    var author: String? = nil
    let width: CGFloat
    let height: CGFloat
    var cornerRadius: CGFloat = 8
    var shadow = true

    var body: some View {
        DecodedCoverImageView(sourceID: sourceID, coverURL: coverURL, localPath: localPath,
                              width: width, height: height, cornerRadius: cornerRadius) {
            DengxiaClothCover(title: title, author: author, width: width, height: height, cornerRadius: cornerRadius)
        }
        .shadow(color: .black.opacity(shadow ? 0.18 : 0), radius: 10, x: 0, y: 8)
    }
}

// MARK: - 封面大卡

/// 封面完整、清晰地立在纸上，带柔和投影；
/// 右侧（或下方）是墨色系统字体书名、说明、进度线和陶土色按钮。不裁封面、不压暗、不铺深色底。
struct DengxiaHeroCard: View {
    let sourceID: String
    let coverURL: String?
    var localPath: String? = nil
    let title: String
    var author: String? = nil
    let kicker: String
    let subtitle: String?
    var blurb: String? = nil
    var progress: Double? = nil
    let buttonTitle: String
    var coverWidth: CGFloat = 124

    private var coverHeight: CGFloat { (coverWidth * 1.42).rounded() }

    var body: some View {
        HStack(alignment: .center, spacing: 20) {
            DengxiaCover(sourceID: sourceID, coverURL: coverURL, localPath: localPath, title: title,
                         author: author, width: coverWidth, height: coverHeight, cornerRadius: 6, shadow: false)
                .modifier(DengxiaLiftedShadow())
            VStack(alignment: .leading, spacing: 0) {
                Text(kicker)
                    .kerning(1)
                    .appFont(size: 12, weight: .medium)
                    .foregroundStyle(Dengxia.link)
                    .lineLimit(1)
                Text(title)
                    .dengxiaTitle(size: 24, bold: true)
                    .foregroundStyle(InkPaper.ink)
                    .modifier(AppTitleSafeRange(
                        text: title,
                        designSize: 24,
                        weight: .semibold,
                        preferredLines: 2,
                        scaleFloor: 0.75
                    ))
                    .padding(.top, 6)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .appFont(size: 13)
                        .foregroundStyle(InkPaper.inkSecondary)
                        .lineLimit(1)
                        .padding(.top, 4)
                }
                if let blurb, !blurb.isEmpty {
                    Text(blurb)
                        .dengxiaTitle(size: 13.5)
                        .foregroundStyle(InkPaper.ink.opacity(0.75))
                        .lineSpacing(4)
                        .lineLimit(3)
                        .padding(.top, 8)
                }
                if let progress {
                    HStack(spacing: 8) {
                        DengxiaProgressLine(progress: progress)
                        Text("\(Int((min(max(progress, 0), 1) * 100).rounded()))%")
                            .appFont(size: 11).monospacedDigit()
                            .foregroundStyle(InkPaper.inkTertiary)
                    }
                    .padding(.top, 12)
                }
                Text("\(buttonTitle) ›")
                    .appFont(size: 14, weight: .medium)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .frame(height: 38)
                    .background(Capsule().fill(InkPaper.accent))
                    .padding(.top, 14)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// 大封面的投影：一层贴边的细影 + 一层向下的柔影，像书平放在纸上。
/// （不做模糊色晕：模糊会被外层滚动视图切成一条带硬边的浅色横带。）
struct DengxiaLiftedShadow: ViewModifier {
    func body(content: Content) -> some View {
        content
            .shadow(color: .black.opacity(0.10), radius: 1.5, x: 0, y: 1)
            .shadow(color: .black.opacity(0.22), radius: 16, x: 0, y: 12)
    }
}

// MARK: - 小部件

/// 白色半透明圆角卡（山水底上的分组）。
struct DengxiaGlassCard: ViewModifier {
    func body(content: Content) -> some View {
        content.background(RoundedRectangle(cornerRadius: 20, style: .continuous).fill(InkPaper.surface.opacity(0.82)))
    }
}

/// 系统字体大标题 + 右侧小字（「默认书架 12 本」「新书强推 ›」）。
struct DengxiaHeading: View {
    let title: String
    var count: String? = nil
    var chevron = false

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            HStack(spacing: 4) {
                Text(title).dengxiaTitle(size: 21, bold: true).foregroundStyle(InkPaper.ink).lineLimit(1)
                if chevron {
                    Image(systemName: "chevron.right").font(.system(size: 13, weight: .bold))
                        .foregroundStyle(InkPaper.ink)
                }
            }
            if let count {
                Text(count).appFont(size: 13).foregroundStyle(InkPaper.inkSecondary)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(.isHeader)
    }
}

/// 胶囊芯片（选中墨色底白字，未选半透明白底）。
struct DengxiaChip: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .appFont(size: 14)
                .foregroundStyle(isSelected ? InkPaper.canvas : InkPaper.ink.opacity(0.85))
                .padding(.horizontal, 16)
                .frame(height: 34)
                .background(Capsule().fill(isSelected ? AnyShapeStyle(InkPaper.ink) : AnyShapeStyle(InkPaper.surface.opacity(0.75))))
                .contentShape(Capsule())
        }
        .buttonStyle(AppPressableButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
