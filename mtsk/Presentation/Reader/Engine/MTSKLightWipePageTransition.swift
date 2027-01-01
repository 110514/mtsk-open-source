//
//  MTSKLightWipePageTransition.swift
//  mtsk
//
//  Stationary soft-feathered light-wipe page transition metrics & UIKit layer coordinator.
//  Dual pages remain pinned at x = 0 while a tight horizontal S-curve feather mask and
//  neutral shadow-to-glow wave sweep cleanly across the viewport (`CAGradientLayer`, `CALayer.mask`).
//

import UIKit

enum MTSKLightWipeDirection: Equatable {
    /// 下一页：柔光与羽化接缝自右向左扫过屏幕，左页轻隐，右页伴随中性柔和微光渐显。
    case forward
    /// 上一页：柔光与羽化接缝自左向右扫过屏幕，右页轻隐，左页伴随中性柔和微光渐显。
    case backward
}

enum MTSKLightWipePageSide: Equatable {
    case left
    case right
}

struct MTSKLightWipeTransitionSpec: Equatable {
    static let featherHalfWidth: CGFloat = 0.075
    static let beamOuterExtent: CGFloat = 0.28
    static let beamInnerExtent: CGFloat = 0.03
    static let rampFraction: CGFloat = 0.12

    static let maskLocations: [NSNumber] = [0.0, 0.16, 0.34, 0.50, 0.66, 0.84, 1.0]
    static let maskAlphas: [CGFloat] = [0.0, 0.04, 0.22, 0.50, 0.78, 0.96, 1.0]

    static let shadowLocations: [NSNumber] = [0.0, 0.26, 0.58, 0.84, 1.0]
    static let shadowProfileAlphas: [CGFloat] = [0.0, 0.28, 1.0, 0.42, 0.0]

    static let highlightLocations: [NSNumber] = [0.0, 0.16, 0.42, 0.72, 1.0]
    static let highlightProfileAlphas: [CGFloat] = [0.0, 0.48, 1.0, 0.28, 0.0]

    let direction: MTSKLightWipeDirection
    let progress: CGFloat
    let seamNormalizedX: CGFloat
    let maskStartPoint: CGPoint
    let maskEndPoint: CGPoint
    let shadowStartPoint: CGPoint
    let shadowEndPoint: CGPoint
    let highlightStartPoint: CGPoint
    let highlightEndPoint: CGPoint
    let shadowPeakAlpha: CGFloat
    let highlightPeakAlpha: CGFloat
    let beamEnvelope: Float

    init(direction: MTSKLightWipeDirection, progress rawProgress: CGFloat, backgroundLuminance rawLuminance: CGFloat) {
        let p = Self.clamp(rawProgress, min: 0, max: 1)
        let luminance = Self.clamp(rawLuminance, min: 0, max: 1)
        let lead = Self.featherHalfWidth
        let seam: CGFloat = switch direction {
        case .forward:
            (1 + lead) - p * (1 + 2 * lead)
        case .backward:
            -lead + p * (1 + 2 * lead)
        }

        let fadeIn = Self.smoothstep(p / Self.rampFraction)
        let fadeOut = Self.smoothstep((1 - p) / Self.rampFraction)
        let envelope = Float(min(fadeIn, fadeOut))

        let sign: CGFloat = (direction == .forward) ? 1 : -1

        self.direction = direction
        self.progress = p
        self.seamNormalizedX = seam
        self.shadowPeakAlpha = Self.lerp(from: 0.17, to: 0.065, t: luminance)
        self.highlightPeakAlpha = Self.lerp(from: 0.08, to: 0.34, t: luminance)
        self.beamEnvelope = envelope

        // Forward 以 seam 为中心向外展开，Backward 将 start/end 沿 seam 水平镜像，可复用同一套 colors/locations。
        self.maskStartPoint = CGPoint(x: seam - sign * Self.featherHalfWidth, y: 0.5)
        self.maskEndPoint = CGPoint(x: seam + sign * Self.featherHalfWidth, y: 0.5)
        self.shadowStartPoint = CGPoint(x: seam - sign * Self.beamOuterExtent, y: 0.5)
        self.shadowEndPoint = CGPoint(x: seam + sign * Self.beamInnerExtent, y: 0.5)
        self.highlightStartPoint = CGPoint(x: seam - sign * Self.beamInnerExtent, y: 0.5)
        self.highlightEndPoint = CGPoint(x: seam + sign * Self.beamOuterExtent, y: 0.5)
    }

    static func resolveDirectionAndProgress(
        leftPosition: CGFloat,
        rightPosition: CGFloat,
        knownOutgoingSide: MTSKLightWipePageSide?,
        scrollDelta: CGFloat
    ) -> (direction: MTSKLightWipeDirection, progress: CGFloat) {
        let direction: MTSKLightWipeDirection = switch knownOutgoingSide {
        case .left:
            .forward
        case .right:
            .backward
        case nil:
            scrollDelta >= 0 ? .forward : .backward
        }
        let rawProgress: CGFloat = switch direction {
        case .forward:
            -leftPosition
        case .backward:
            rightPosition
        }
        return (direction, clamp(rawProgress, min: 0, max: 1))
    }

    static func estimatedBackgroundLuminance(
        backgroundColor: UIColor,
        fallbackTextColor: UIColor,
        traitCollection: UITraitCollection
    ) -> CGFloat {
        if let bgLum = relativeLuminance(of: backgroundColor, traitCollection: traitCollection) {
            return bgLum
        }
        if let textLum = relativeLuminance(of: fallbackTextColor, traitCollection: traitCollection) {
            return textLum > 0.5 ? 0.14 : 0.85
        }
        return traitCollection.userInterfaceStyle == .dark ? 0.14 : 0.85
    }

    static func relativeLuminance(of color: UIColor, traitCollection: UITraitCollection) -> CGFloat? {
        let resolved = color.resolvedColor(with: traitCollection)
        var r: CGFloat = 0
        var g: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        if resolved.getRed(&r, green: &g, blue: &b, alpha: &a) {
            return clamp(0.2126 * r + 0.7152 * g + 0.0722 * b, min: 0, max: 1)
        }
        var white: CGFloat = 0
        if resolved.getWhite(&white, alpha: &a) {
            return clamp(white, min: 0, max: 1)
        }
        return nil
    }

    private static func clamp(_ value: CGFloat, min minValue: CGFloat, max maxValue: CGFloat) -> CGFloat {
        Swift.max(minValue, Swift.min(maxValue, value))
    }

    private static func lerp(from a: CGFloat, to b: CGFloat, t: CGFloat) -> CGFloat {
        a + (b - a) * t
    }

    private static func smoothstep(_ t: CGFloat) -> CGFloat {
        let x = clamp(t, min: 0, max: 1)
        return x * x * (3 - 2 * x)
    }
}

@MainActor
final class MTSKLightWipeLayerCoordinator {
    private final class MaskGradientLayer: CAGradientLayer {}
    private final class BeamGradientLayer: CAGradientLayer {
        var cachedIsHighlight: Bool?
        var cachedPeakAlpha: CGFloat?
    }

    static let beamLayerName = "MTSKLightWipeBeamLayer"

    private static let transitionEpsilon: CGFloat = 0.0005
    private static let maskCGColors: [CGColor] = MTSKLightWipeTransitionSpec.maskAlphas.map {
        UIColor.black.withAlphaComponent($0).cgColor
    }

    weak var restingPageView: UIView?
    var programmaticDirection: UIPageViewController.NavigationDirection?
    weak var programmaticTargetVCView: UIView?
    var lastRestingOriginX: CGFloat?

    func clearProgrammaticState() {
        programmaticDirection = nil
        programmaticTargetVCView = nil
    }

    func apply(
        in scrollView: UIScrollView,
        backgroundLuminance: CGFloat,
        currentVisibleVCView: UIView?,
        reduceMotion: Bool
    ) {
        let width = scrollView.bounds.width
        guard width > 1 else { return }
        let originX = scrollView.contentOffset.x

        let pagePairs: [(page: UIView, position: CGFloat)] = scrollView.subviews
            .filter { abs($0.bounds.width - width) < 1 }
            .map { page in
                // 用 center 而不是 frame：frame 会把我们自己加的 transform 算进去。
                let position = (page.center.x - page.bounds.width / 2 - originX) / width
                return (page, position)
            }

        let eps = Self.transitionEpsilon
        let leftCandidate = pagePairs.first { $0.position > -1 + eps && $0.position < -eps }
        let rightCandidate = pagePairs.first { $0.position > eps && $0.position < 1 - eps }
        let restingCandidate = pagePairs.first { abs($0.position) <= eps && pageHasContent($0.page) }

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        defer { CATransaction.commit() }

        if reduceMotion {
            if let resting = restingCandidate {
                restingPageView = resting.page
                lastRestingOriginX = originX
            }
            resetAppearance(on: pagePairs.map(\.page))
            return
        }

        guard let left = leftCandidate,
              let right = rightCandidate,
              pageHasContent(left.page),
              pageHasContent(right.page) else {
            if let resting = restingCandidate {
                restingPageView = resting.page
                lastRestingOriginX = originX
                resetAppearance(on: pagePairs.map(\.page))
                return
            }
            if let sole = [leftCandidate, rightCandidate].compactMap({ $0 }).first(where: { pageHasContent($0.page) }) {
                let others = pagePairs.map(\.page).filter { $0 !== sole.page }
                resetAppearance(on: others)
                sole.page.transform = CGAffineTransform(translationX: -sole.position * width, y: 0)
                sole.page.layer.zPosition = 0
                sole.page.layer.opacity = 1
                if sole.page.layer.mask is MaskGradientLayer {
                    sole.page.layer.mask = nil
                }
                hideBeamLayer(on: sole.page)
                return
            }
            resetAppearance(on: pagePairs.map(\.page))
            return
        }

        let outgoingSide = resolveOutgoingSide(
            leftPage: left.page,
            rightPage: right.page,
            currentVisibleVCView: currentVisibleVCView
        )
        let scrollDelta = lastRestingOriginX.map { originX - $0 } ?? 0
        let (direction, progress) = MTSKLightWipeTransitionSpec.resolveDirectionAndProgress(
            leftPosition: left.position,
            rightPosition: right.position,
            knownOutgoingSide: outgoingSide,
            scrollDelta: scrollDelta
        )

        let outgoing = (direction == .forward) ? left : right
        let incoming = (direction == .forward) ? right : left

        // 非参与过渡的离屏缓冲页统一复位，避免对象池/容器复用残留遮罩或光影。
        let unrelated = pagePairs
            .map(\.page)
            .filter { $0 !== outgoing.page && $0 !== incoming.page }
        resetAppearance(on: unrelated)

        // 双页均锚定在屏幕 x = 0，保持正文、页眉页脚与背景纹理严格对齐。
        outgoing.page.transform = CGAffineTransform(translationX: -outgoing.position * width, y: 0)
        incoming.page.transform = CGAffineTransform(translationX: -incoming.position * width, y: 0)
        outgoing.page.layer.zPosition = 0
        incoming.page.layer.zPosition = 1
        outgoing.page.layer.opacity = 1
        incoming.page.layer.opacity = 1
        let spec = MTSKLightWipeTransitionSpec(
            direction: direction,
            progress: progress,
            backgroundLuminance: backgroundLuminance
        )

        // 1. 迁出页：置于下层 + 接缝前侧中性暗影槽
        if outgoing.page.layer.mask is MaskGradientLayer {
            outgoing.page.layer.mask = nil
        }
        applyBeamLayer(
            on: outgoing.page,
            isHighlight: false,
            peakAlpha: spec.shadowPeakAlpha,
            profileAlphas: MTSKLightWipeTransitionSpec.shadowProfileAlphas,
            locations: MTSKLightWipeTransitionSpec.shadowLocations,
            startPoint: spec.shadowStartPoint,
            endPoint: spec.shadowEndPoint,
            opacity: spec.beamEnvelope
        )

        // 2. 迁入页：置于上层 + 紧凑水平 S 曲线羽化渐显遮罩 + 纯净中性微光波峰
        applyMaskLayer(on: incoming.page, startPoint: spec.maskStartPoint, endPoint: spec.maskEndPoint)
        applyBeamLayer(
            on: incoming.page,
            isHighlight: true,
            peakAlpha: spec.highlightPeakAlpha,
            profileAlphas: MTSKLightWipeTransitionSpec.highlightProfileAlphas,
            locations: MTSKLightWipeTransitionSpec.highlightLocations,
            startPoint: spec.highlightStartPoint,
            endPoint: spec.highlightEndPoint,
            opacity: spec.beamEnvelope
        )
    }

    func resetAll(in scrollView: UIScrollView?) {
        clearProgrammaticState()
        guard let scrollView else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        resetAppearance(on: scrollView.subviews)
        CATransaction.commit()
    }

    private func resolveOutgoingSide(
        leftPage: UIView,
        rightPage: UIView,
        currentVisibleVCView: UIView?
    ) -> MTSKLightWipePageSide? {
        if let targetView = programmaticTargetVCView {
            if targetView.isDescendant(of: rightPage) { return .left }
            if targetView.isDescendant(of: leftPage) { return .right }
        }
        if let direction = programmaticDirection {
            return direction == .forward ? .left : .right
        }
        if let resting = restingPageView {
            if resting === leftPage { return .left }
            if resting === rightPage { return .right }
        }
        if let visibleView = currentVisibleVCView {
            if visibleView.isDescendant(of: leftPage) { return .left }
            if visibleView.isDescendant(of: rightPage) { return .right }
        }
        return nil
    }

    private func pageHasContent(_ page: UIView) -> Bool {
        page.subviews.contains { !$0.isHidden }
    }

    private func resetAppearance(on pages: [UIView]) {
        for page in pages {
            page.transform = .identity
            page.layer.zPosition = 0
            page.layer.opacity = 1
            if page.layer.mask is MaskGradientLayer {
                page.layer.mask = nil
            }
            hideBeamLayer(on: page)
        }
    }

    private func applyMaskLayer(on page: UIView, startPoint: CGPoint, endPoint: CGPoint) {
        let maskLayer: MaskGradientLayer
        if let existing = page.layer.mask as? MaskGradientLayer {
            maskLayer = existing
        } else {
            let created = MaskGradientLayer()
            created.type = .axial
            created.locations = MTSKLightWipeTransitionSpec.maskLocations
            created.colors = Self.maskCGColors
            page.layer.mask = created
            maskLayer = created
        }
        if maskLayer.frame != page.bounds {
            maskLayer.frame = page.bounds
        }
        maskLayer.startPoint = startPoint
        maskLayer.endPoint = endPoint
    }

    func beamLayer(on page: UIView) -> CALayer? {
        existingBeamLayer(on: page)
    }

    private func existingBeamLayer(on page: UIView) -> BeamGradientLayer? {
        page.layer.sublayers?.first(where: { $0 is BeamGradientLayer }) as? BeamGradientLayer
    }

    private func applyBeamLayer(
        on page: UIView,
        isHighlight: Bool,
        peakAlpha: CGFloat,
        profileAlphas: [CGFloat],
        locations: [NSNumber],
        startPoint: CGPoint,
        endPoint: CGPoint,
        opacity: Float
    ) {
        let beamLayer: BeamGradientLayer
        if let existing = existingBeamLayer(on: page) {
            beamLayer = existing
        } else {
            let created = BeamGradientLayer()
            created.name = Self.beamLayerName
            created.type = .axial
            created.zPosition = 999
            page.layer.addSublayer(created)
            beamLayer = created
        }
        if beamLayer.frame != page.bounds {
            beamLayer.frame = page.bounds
        }
        if beamLayer.cachedIsHighlight != isHighlight || beamLayer.cachedPeakAlpha != peakAlpha {
            let baseColor: UIColor = isHighlight ? .white : .black
            beamLayer.locations = locations
            beamLayer.colors = profileAlphas.map {
                baseColor.withAlphaComponent($0 * peakAlpha).cgColor
            }
            beamLayer.cachedIsHighlight = isHighlight
            beamLayer.cachedPeakAlpha = peakAlpha
        }
        beamLayer.startPoint = startPoint
        beamLayer.endPoint = endPoint
        beamLayer.opacity = opacity
        beamLayer.isHidden = opacity <= 0.0005
    }

    private func hideBeamLayer(on page: UIView) {
        guard let beam = existingBeamLayer(on: page) else {
            return
        }
        beam.isHidden = true
        beam.opacity = 0
    }
}
