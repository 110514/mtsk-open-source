import SwiftUI
import UIKit

extension ReaderStatusBarMode {
    static func stored(_ value: Int) -> Self { Self(rawValue: value) ?? .hidden }

    var colorScheme: ColorScheme? {
        switch self {
        case .hidden, .automatic: return nil
        case .light: return .dark
        case .dark: return .light
        }
    }
}

enum ReaderStatusBarVisibility: Int, CaseIterable, Identifiable {
    static let defaultsKey = "r_statusBarVisibility"
    case hidden = 0
    case always = 1
    case menu = 2

    var id: Int { rawValue }

    static func stored(_ value: Int, legacyMode: ReaderStatusBarMode) -> Self {
        Self(rawValue: value) ?? (legacyMode == .hidden ? .hidden : .always)
    }

    var title: String {
        switch self {
        case .hidden: return String(localized: "不显示")
        case .always: return String(localized: "始终显示")
        case .menu: return String(localized: "仅菜单")
        }
    }

    func isHidden(menuVisible: Bool) -> Bool {
        self == .hidden || (self == .menu && !menuVisible)
    }
}

struct ReaderStatusBarSettings: View {
    var segmentedStyle: AppSegmentedStyle = .surface
    @AppStorage("r_statusBarStatus") private var storedMode = 0
    @AppStorage(ReaderStatusBarVisibility.defaultsKey) private var storedVisibility = -1

    var body: some View {
        AppSegmentedControl(
            options: ReaderStatusBarVisibility.allCases.map { ($0, $0.title) },
            selection: Binding(
                get: { ReaderStatusBarVisibility.stored(storedVisibility, legacyMode: .stored(storedMode)) },
                set: { storedVisibility = $0.rawValue }
            ),
            style: segmentedStyle,
            height: 32,
            accessibilityIdentifier: "reader.systemStatusBar.visibility"
        )
        AppSegmentedControl(
            options: [
                (ReaderStatusBarMode.automatic.rawValue, String(localized: "随背景")),
                (ReaderStatusBarMode.light.rawValue, String(localized: "白色")),
                (ReaderStatusBarMode.dark.rawValue, String(localized: "黑色"))
            ],
            selection: Binding(
                get: { storedMode == 1 || storedMode == 3 ? storedMode : ReaderStatusBarMode.automatic.rawValue },
                set: { value in
                    // Materialize legacy visibility before changing the old color/visibility value.
                    if ReaderStatusBarVisibility(rawValue: storedVisibility) == nil {
                        storedVisibility = ReaderStatusBarVisibility.stored(storedVisibility, legacyMode: .stored(storedMode)).rawValue
                    }
                    storedMode = value
                }
            ),
            style: segmentedStyle,
            height: 32,
            accessibilityIdentifier: "reader.systemStatusBar.mode"
        )
    }
}

enum ReaderSystemStatusBarPolicy {
    static func resolved(
        storedMode: Int,
        storedVisibility: Int,
        menuVisible: Bool,
        backgroundColor: Color?,
        inheritedScheme: ColorScheme
    ) -> (hidden: Bool, colorScheme: ColorScheme?) {
        let mode = ReaderStatusBarMode.stored(storedMode)
        let visibility = ReaderStatusBarVisibility.stored(storedVisibility, legacyMode: mode)
        let hidden = visibility.isHidden(menuVisible: menuVisible)
        let colorScheme: ColorScheme?
        if hidden {
            colorScheme = nil
        } else {
            colorScheme = mode.colorScheme ?? automaticColorScheme(
                backgroundColor: backgroundColor,
                inheritedScheme: inheritedScheme
            )
        }
        return (hidden: hidden, colorScheme: colorScheme)
    }

    static func automaticColorScheme(backgroundColor: Color?, inheritedScheme: ColorScheme) -> ColorScheme {
        guard let backgroundColor else { return inheritedScheme }
        let traits = UITraitCollection(userInterfaceStyle: inheritedScheme == .dark ? .dark : .light)
        guard let luminance = MTSKLightWipeTransitionSpec.relativeLuminance(
            of: UIColor(backgroundColor), traitCollection: traits
        ) else { return inheritedScheme }
        return luminance < 0.5 ? .dark : .light
    }
}

/// All readers share the device preference independently of their page widgets.
private struct ReaderSystemStatusBarModifier: ViewModifier {
    var isExiting = false
    var followsSystemAppearance = false
    var isFullPlayerPresented = false
    var menuVisible = false
    var backgroundColor: Color?
    /// 调用方已解析出的外框明暗；nil 时沿用环境明暗。
    var resolvedColorScheme: ColorScheme?
    @Environment(\.colorScheme) private var inheritedScheme
    @AppStorage("r_statusBarStatus") private var storedMode = 0
    @AppStorage(ReaderStatusBarVisibility.defaultsKey) private var storedVisibility = -1

    func body(content: Content) -> some View {
        let resolved = ReaderSystemStatusBarPolicy.resolved(
            storedMode: storedMode,
            storedVisibility: storedVisibility,
            menuVisible: menuVisible,
            backgroundColor: backgroundColor,
            inheritedScheme: resolvedColorScheme ?? inheritedScheme
        )
        content.preference(key: ReaderSystemStatusBarPreference.self, value: isExiting ? nil : .init(
            hidden: resolved.hidden, colorScheme: resolved.colorScheme,
            followsSystemAppearance: followsSystemAppearance, isFullPlayerPresented: isFullPlayerPresented
        ))
    }
}

private struct ReaderPresentationAppearance: Equatable {
    let hidden: Bool
    let colorScheme: ColorScheme?
    let followsSystemAppearance: Bool
    let isFullPlayerPresented: Bool
}

private struct ReaderSystemStatusBarPreference: PreferenceKey {
    static let defaultValue: ReaderPresentationAppearance? = nil

    static func reduce(value: inout ReaderPresentationAppearance?, nextValue: () -> ReaderPresentationAppearance?) {
        if let next = nextValue() { value = next }
    }
}

private struct ReaderSystemColorSchemeKey: EnvironmentKey {
    static let defaultValue: ColorScheme? = nil
}

private struct AppRootColorSchemeKey: EnvironmentKey {
    static let defaultValue: ColorScheme? = nil
}

extension EnvironmentValues {
    var readerSystemColorScheme: ColorScheme? {
        get { self[ReaderSystemColorSchemeKey.self] }
        set { self[ReaderSystemColorSchemeKey.self] = newValue }
    }

    /// 根外观固定为日间/夜间或固定色主题时的方案；nil 表示自适应主题应跟随真实系统明暗。
    var appRootColorScheme: ColorScheme? {
        get { self[AppRootColorSchemeKey.self] }
        set { self[AppRootColorSchemeKey.self] = newValue }
    }
}

/// Status-bar preferences must reach the presentation host outside NavigationStack.
/// Keep the content's color scheme independent of the system glyph color.
private struct ReaderSystemStatusBarHost: ViewModifier {
    let defaultColorScheme: ColorScheme?
    let isFullPlayerPresented: Bool
    @Environment(\.colorScheme) private var inheritedScheme
    @State private var readerAppearance: ReaderPresentationAppearance?
    @State private var contentScheme: ColorScheme?
    @State private var systemScheme: ColorScheme?

    func body(content: Content) -> some View {
        let followsSystem = isFullPlayerPresented || readerAppearance?.isFullPlayerPresented == true
        // The reader may force a scheme for its status-bar glyphs. Let the
        // full-screen player inherit the device scheme for its own presentation.
        content
            .environment(\.colorScheme, followsSystem ? inheritedScheme : (defaultColorScheme ?? contentScheme ?? inheritedScheme))
            .environment(\.appRootColorScheme, defaultColorScheme)
            .environment(\.readerSystemColorScheme, systemScheme)
            .statusBar(hidden: !followsSystem && readerAppearance?.hidden == true)
            .preferredColorScheme(followsSystem ? nil : (readerAppearance?.colorScheme ?? defaultColorScheme))
            .onPreferenceChange(ReaderSystemStatusBarPreference.self) { next in
                if let current = readerAppearance, let next,
                   current.hidden != next.hidden || current.colorScheme != next.colorScheme {
                    // A status-bar option changes the host presentation traits.
                    // Keep that update out of the reader's chrome transitions.
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { readerAppearance = next }
                    return
                }
                if readerAppearance == nil, next != nil { contentScheme = inheritedScheme }
                if next == nil { contentScheme = nil }
                readerAppearance = next
            }
            .background {
                ReaderSystemColorSchemeProbe(scheme: $systemScheme,
                                             followsSystem: readerAppearance?.followsSystemAppearance == true)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .overlay(alignment: .topLeading) {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-ui-test-status-bar-state") {
                    ReaderSystemStatusBarProbe().frame(width: 1, height: 1)
                        .allowsHitTesting(false)
                }
                #endif
            }
    }
}

/// Read the display's appearance above the app and status bar overrides.
private struct ReaderSystemColorSchemeProbe: UIViewRepresentable {
    @Binding var scheme: ColorScheme?
    let followsSystem: Bool
    @Environment(\.scenePhase) private var scenePhase

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ view: Probe, context: Context) {
        view.onChange = { next in
            if scheme != next { scheme = next }
        }
        view.setSampling(followsSystem && scenePhase == .active)
        if scenePhase == .active { view.refresh() }
    }

    static func dismantleUIView(_ view: Probe, coordinator: ()) {
        view.setSampling(false)
    }

    final class Probe: UIView {
        var onChange: ((ColorScheme) -> Void)?
        private var stopObserving: (() -> Void)?
        private var refreshPending = false
        private var samplesAppearance = false
        private var timer: Timer?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            stopObserving?()
            stopObserving = nil
            if #available(iOS 17.0, *), let scene = window?.windowScene {
                let registration = scene.registerForTraitChanges([UITraitUserInterfaceStyle.self]) { [weak self]
                    (_: UIWindowScene, _: UITraitCollection) in
                    self?.refresh()
                }
                stopObserving = { [weak scene] in scene?.unregisterForTraitChanges(registration) }
            }
            updateTimer()
            refresh()
        }

        override func traitCollectionDidChange(_ previousTraitCollection: UITraitCollection?) {
            super.traitCollectionDidChange(previousTraitCollection)
            if #unavailable(iOS 17.0) { refresh() }
        }

        func setSampling(_ enabled: Bool) {
            samplesAppearance = enabled
            updateTimer()
        }

        private func updateTimer() {
            guard samplesAppearance, window != nil else {
                timer?.invalidate()
                timer = nil
                return
            }
            guard timer == nil else { return }
            // A fixed presentation can suppress the scene's trait callback.
            // Read the display once a second while automatic reading is active.
            timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.refresh() }
            }
            timer?.tolerance = 0.25
        }

        func refresh() {
            guard !refreshPending else { return }
            refreshPending = true
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                refreshPending = false
                guard let scene = window?.windowScene else { return }
                let display = scene.screen.traitCollection.userInterfaceStyle
                switch display == .unspecified ? scene.traitCollection.userInterfaceStyle : display {
                case .dark: onChange?(.dark)
                case .light: onChange?(.light)
                default: break
                }
            }
        }
    }
}

/// Player sheets can inherit a reader's forced status-bar appearance from the
/// presenting view. Resolve their appearance from the display while presented.
private struct PlayerSystemAppearance: ViewModifier {
    @Environment(\.colorScheme) private var inheritedScheme
    @Environment(\.readerSystemColorScheme) private var rootSystemScheme
    @State private var displayScheme: ColorScheme?

    func body(content: Content) -> some View {
        let scheme = displayScheme ?? rootSystemScheme
        content
            .environment(\.colorScheme, scheme ?? inheritedScheme)
            .preferredColorScheme(scheme)
            .background {
                ReaderSystemColorSchemeProbe(scheme: $displayScheme, followsSystem: true)
                    .frame(width: 0, height: 0)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
    }
}

#if DEBUG
/// Read the system's actual state for UI tests, not the requested preference.
private struct ReaderSystemStatusBarProbe: UIViewRepresentable {
    func makeUIView(context: Context) -> Probe {
        let view = Probe()
        view.isAccessibilityElement = true
        view.accessibilityIdentifier = "reader.systemStatusBar.actual"
        view.accessibilityLabel = "系统状态栏诊断"
        return view
    }

    func updateUIView(_ view: Probe, context: Context) {}

    final class Probe: UIView {
        override var accessibilityValue: String? {
            get {
                guard let manager = window?.windowScene?.statusBarManager else { return "unavailable" }
                let state = manager.isStatusBarHidden ? "hidden"
                    : manager.statusBarStyle == .lightContent ? "visible:white" : "visible:black"
                let alpha = navigationBar(in: window?.rootViewController).map { String(format: "%.2f", $0.alpha) } ?? "none"
                let viewport = readerHost(in: window?.rootViewController).map {
                    "viewportChanges=\(max(0, $0.debugViewportHistory.count - 1));viewports=\($0.debugViewportHistory)"
                } ?? "noReader"
                return "\(state);navAlpha=\(alpha);theme=\(AppTheme.current.id);\(viewport)"
            }
            set {}
        }

        private func navigationBar(in controller: UIViewController?) -> UINavigationBar? {
            guard let controller else { return nil }
            if let presented = controller.presentedViewController { return navigationBar(in: presented) }
            if let navigation = controller as? UINavigationController { return navigation.navigationBar }
            return controller.children.lazy.compactMap { self.navigationBar(in: $0) }.first
        }

        private func readerHost(in controller: UIViewController?) -> MTSKReaderEngineHostViewController? {
            guard let controller else { return nil }
            if let presented = controller.presentedViewController { return readerHost(in: presented) }
            if let navigation = controller as? UINavigationController { return readerHost(in: navigation.topViewController) }
            if let host = controller as? MTSKReaderEngineHostViewController { return host }
            return controller.children.lazy.compactMap { self.readerHost(in: $0) }.first
        }

    }
}
#endif

extension View {
    func playerFollowsSystemAppearance() -> some View {
        modifier(PlayerSystemAppearance())
    }

    func readerSystemStatusBar(
        isExiting: Bool = false, followsSystemAppearance: Bool = false, isFullPlayerPresented: Bool = false,
        menuVisible: Bool = false, backgroundColor: Color? = nil, resolvedColorScheme: ColorScheme? = nil
    ) -> some View {
        modifier(ReaderSystemStatusBarModifier(isExiting: isExiting, followsSystemAppearance: followsSystemAppearance,
                                               isFullPlayerPresented: isFullPlayerPresented,
                                               menuVisible: menuVisible, backgroundColor: backgroundColor,
                                               resolvedColorScheme: resolvedColorScheme))
    }

    func readerSystemStatusBarHost(defaultColorScheme: ColorScheme?, isFullPlayerPresented: Bool = false) -> some View {
        modifier(ReaderSystemStatusBarHost(defaultColorScheme: defaultColorScheme, isFullPlayerPresented: isFullPlayerPresented))
    }
}
