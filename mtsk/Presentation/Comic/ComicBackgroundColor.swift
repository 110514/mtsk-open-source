import UIKit

/// 漫画图片以外的上下留白（漫画背景）颜色；与系统明暗、翻页方式解耦。
enum ComicBackgroundColor: String, CaseIterable, Hashable, Identifiable, Sendable {
    case system
    case white
    case offWhite
    case black

    var id: String { rawValue }

    var title: String {
        switch self {
        case .system: return "跟随系统"
        case .white: return "纯白"
        case .offWhite: return "灰白"
        case .black: return "黑色"
        }
    }

    var color: UIColor {
        switch self {
        case .system: return .systemBackground
        case .white: return .white
        case .offWhite: return UIColor(white: 0.95, alpha: 1)
        case .black: return .black
        }
    }

    /// 固定颜色不随系统明暗切换；覆盖引擎视图的界面风格，保证占位与错误等系统色文字可读。
    var interfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: return .unspecified
        case .white, .offWhite: return .light
        case .black: return .dark
        }
    }

    /// 原生章节页脚等自绘文字的灰度；跟随系统时保持原有固定灰色。
    var secondaryTextColor: UIColor {
        switch self {
        case .black: return UIColor(white: 0.72, alpha: 1)
        case .system, .white, .offWhite: return UIColor(white: 90.0 / 255.0, alpha: 1)
        }
    }

    static func fromStoredValue(_ rawValue: String?) -> ComicBackgroundColor {
        rawValue.flatMap(ComicBackgroundColor.init(rawValue:)) ?? .system
    }

    /// 将底色与对应的系统文字明暗一起应用到漫画内容视图。
    func apply(to view: UIView) {
        view.backgroundColor = color
        view.overrideUserInterfaceStyle = interfaceStyle
    }
}
