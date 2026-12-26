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

    /// 解析后的实际底色：跟随系统时按真实设备明暗解析系统背景（夜间为黑、日间为白）；
    /// 用户手动选择的纯白、灰白、黑色不受系统明暗影响。此方法只决定渲染，不改写已保存的选项。
    func resolvedColor(systemIsDark: Bool) -> UIColor {
        guard self == .system else { return color }
        let traits = UITraitCollection(userInterfaceStyle: systemIsDark ? .dark : .light)
        return color.resolvedColor(with: traits)
    }

    /// 固定颜色不随系统明暗切换；跟随系统时显式采用真实设备明暗，保证占位与错误等系统色文字可读。
    func resolvedInterfaceStyle(systemIsDark: Bool) -> UIUserInterfaceStyle {
        guard self == .system else { return interfaceStyle }
        return systemIsDark ? .dark : .light
    }

    /// 原生章节页脚等自绘文字的灰度；跟随系统时按设备明暗选择对比度。
    func secondaryTextColor(systemIsDark: Bool) -> UIColor {
        switch self {
        case .black: return UIColor(white: 0.72, alpha: 1)
        case .system where systemIsDark: return UIColor(white: 0.72, alpha: 1)
        case .system, .white, .offWhite: return UIColor(white: 90.0 / 255.0, alpha: 1)
        }
    }

    static func fromStoredValue(_ rawValue: String?) -> ComicBackgroundColor {
        rawValue.flatMap(ComicBackgroundColor.init(rawValue:)) ?? .system
    }

    /// 将底色与对应的系统文字明暗一起应用到漫画内容视图。
    func apply(to view: UIView, systemIsDark: Bool) {
        view.backgroundColor = resolvedColor(systemIsDark: systemIsDark)
        view.overrideUserInterfaceStyle = resolvedInterfaceStyle(systemIsDark: systemIsDark)
    }
}
