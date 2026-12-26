//
//  MTSKBatteryIndicatorView.swift
//  mtsk
//
//  页脚电池图标。与 SwiftUI 外层状态栏的 batteryIndicator 保持同一视觉规格：
//  18×8 圆角外框 + 内填充 + 1.5×4 电极。阅读内核需要自己画一份，才能在分页模式
//  下让「显示电池」（图标）与「显示电池电量」（百分比）成为两个独立开关。
//

import UIKit

final class MTSKBatteryIndicatorView: UIView {
    /// 默认基准图标尺寸（含电极），与 11pt 页脚字号对齐。
    static let indicatorSize = ReaderPageFooterStyle.baselineBatterySize

    /// 动态目标尺寸，由 `ReaderPageBarLayoutSolver` 按字号求解出的电池图标尺寸写入。
    var targetSize: CGSize = MTSKBatteryIndicatorView.indicatorSize {
        didSet {
            guard oldValue != targetSize else { return }
            invalidateIntrinsicContentSize()
            setNeedsLayout()
        }
    }

    /// 0...1。负值（电量未知）按 0 处理。
    var level: Float = 0 {
        didSet {
            guard oldValue != level else { return }
            setNeedsLayout()
        }
    }

    var tint: UIColor = .secondaryLabel {
        didSet { applyTint() }
    }

    private let bodyView = UIView()
    private let fillView = UIView()
    private let nubView = UIView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        setupUI()
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        setupUI()
    }

    override var intrinsicContentSize: CGSize {
        targetSize
    }

    private func setupUI() {
        isAccessibilityElement = false
        isUserInteractionEnabled = false
        backgroundColor = .clear

        bodyView.backgroundColor = .clear
        addSubview(bodyView)
        bodyView.addSubview(fillView)
        addSubview(nubView)

        applyTint()
    }

    private func applyTint() {
        bodyView.layer.borderColor = tint.cgColor
        fillView.backgroundColor = tint
        nubView.backgroundColor = tint
    }

    override func layoutSubviews() {
        super.layoutSubviews()

        let canvas = (bounds.width > 0 && bounds.height > 0) ? bounds.size : targetSize
        guard canvas.width > 0, canvas.height > 0 else { return }

        let widthRatio = canvas.width / Self.indicatorSize.width
        let heightRatio = canvas.height / Self.indicatorSize.height
        let scale = max(0.5, min(widthRatio, heightRatio))

        let nubWidth = max(1.2, 1.5 * scale)
        let nubSpacing = max(0.5, 0.5 * scale)
        let bodyWidth = max(4, canvas.width - nubWidth - nubSpacing)
        let bodyHeight = max(4, canvas.height)
        let nubHeight = max(2, min(bodyHeight - 1, 4.2 * scale))

        let borderWidth = max(0.8, 0.9 * scale)
        let bodyCornerRadius = max(1.2, 1.8 * scale)
        let fillInset = max(1.0, 1.2 * scale)
        let fillCornerRadius = max(0.6, 0.8 * scale)

        bodyView.layer.borderWidth = borderWidth
        bodyView.layer.cornerRadius = bodyCornerRadius
        fillView.layer.cornerRadius = fillCornerRadius
        nubView.layer.cornerRadius = max(0.5, 0.6 * scale)

        bodyView.frame = CGRect(x: 0, y: 0, width: bodyWidth, height: bodyHeight)
        nubView.frame = CGRect(
            x: bodyWidth + nubSpacing,
            y: (bodyHeight - nubHeight) / 2,
            width: nubWidth,
            height: nubHeight
        )

        let clamped = max(0, min(1, level))
        let availableWidth = max(0, bodyWidth - fillInset * 2)
        // 与 SwiftUI 版本一致：最低保留按比例缩放的最小填充，避免低电量时图标看起来是空的。
        let minFill = min(availableWidth, max(1.5, 1.5 * scale))
        let fillWidth = max(minFill, availableWidth * CGFloat(clamped))
        fillView.frame = CGRect(
            x: fillInset,
            y: fillInset,
            width: fillWidth,
            height: max(1, bodyHeight - fillInset * 2)
        )
    }
}
