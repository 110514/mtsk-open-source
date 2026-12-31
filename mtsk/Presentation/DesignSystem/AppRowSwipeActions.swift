import UIKit

/// UIKit 根据承载操作的行高决定胶囊外形。书源和书架使用同一套尺寸与操作顺序。
/// 左滑统一使用等尺寸 SF Symbols 图标，避免「置顶（2字）」与「取消置顶（4字）」宽度翻倍导致按钮大小不统一，
/// 同时完整保留 `accessibilityLabel` 供 VoiceOver 朗读。
@MainActor
enum AppRowSwipeActions {
    static var rowHeight: CGFloat { AppSkinLayout.active.siteManager.isInk ? 50 : 44 }

    static func configuration(
        isPinned: Bool,
        middleTitle: String,
        middleSystemImage: String = "square.and.arrow.up",
        onDelete: @escaping () -> Void,
        onMiddle: @escaping () -> Void,
        onPin: @escaping () -> Void
    ) -> UISwipeActionsConfiguration {
        let symbolConfig = UIImage.SymbolConfiguration(pointSize: 16, weight: .semibold)
        func action(
            accessibilityLabel: String,
            systemImage: String,
            style: UIContextualAction.Style,
            color: UIColor,
            perform: @escaping () -> Void
        ) -> UIContextualAction {
            let action = UIContextualAction(style: style, title: nil) { _, _, completion in
                perform()
                completion(true)
            }
            action.image = UIImage(systemName: systemImage, withConfiguration: symbolConfig)
            action.backgroundColor = color
            action.accessibilityLabel = accessibilityLabel
            return action
        }

        let pinLabel = isPinned ? String(localized: "取消置顶") : String(localized: "置顶")
        let pinImage = isPinned ? "pin.slash" : "pin"
        let config = UISwipeActionsConfiguration(actions: [
            action(
                accessibilityLabel: String(localized: "删除"),
                systemImage: "trash",
                style: .destructive,
                color: AppRowActionColor.delete,
                perform: onDelete
            ),
            action(
                accessibilityLabel: middleTitle,
                systemImage: middleSystemImage,
                style: .normal,
                color: AppRowActionColor.share,
                perform: onMiddle
            ),
            action(
                accessibilityLabel: pinLabel,
                systemImage: pinImage,
                style: .normal,
                color: AppRowActionColor.pin,
                perform: onPin
            )
        ])
        config.performsFirstActionWithFullSwipe = false
        return config
    }
}
