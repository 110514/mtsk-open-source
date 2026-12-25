import SwiftUI
import UIKit
import WebKit

/// A value snapshot keeps WebKit updates independent of scrolling and chrome changes.
struct LocalPublicationStyle: Equatable {
    struct TypographyParameters: Equatable {
        let fontFace: String
        let family: String
        let size: CGFloat
        let cssWeight: Int
        let lineHeight: CGFloat
        let horizontalPadding: CGFloat
        let align: String
        let wordSpacing: CGFloat
        let paragraphSpacing: CGFloat
        let headIndentCharacters: CGFloat
        let titleAlign: String
        let titleSize: CGFloat
        let titleLineHeight: CGFloat
        let titleTopSpacing: CGFloat
        let titleBottomSpacing: CGFloat
    }

    let css: String

    init(css: String) {
        self.css = css
    }

    @MainActor init(
        preferences: ReaderPreferencesStore,
        theme: ReaderThemeOption,
        preservesPublisherStyles: Bool = false,
        isFixedLayout: Bool = false
    ) {
        let color = UIColor(theme.textColor)
        var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 1
        color.getRed(&r, green: &g, blue: &b, alpha: &a)
        let ink = "rgba(\(Int(r * 255)),\(Int(g * 255)),\(Int(b * 255)),\(a))"
        if preservesPublisherStyles || isFixedLayout {
            css = Self.makeCSS(
                ink: ink,
                isDark: theme.isDark,
                preservesPublisherStyles: preservesPublisherStyles,
                isFixedLayout: isFixedLayout
            )
            return
        }
        let size = min(max(preferences.fontSize, 14), 32)
        let fontName = ReaderFontOption.normalizedFontName(preferences.fontName)
        let font = UIFont(name: fontName, size: size) ?? UIFont.systemFont(ofSize: size)
        let imported = ReaderAppearanceLibrary.shared.fonts.first { $0.postScriptName == fontName }
        let safeName = fontName.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
        let family = imported != nil ? "'MTSKImportedFont'" : (fontName.isEmpty ? "-apple-system" : "'\(safeName)'")
        let fontFace = imported.map {
            "@font-face{font-family:'MTSKImportedFont';src:url('mtsk-reader-font://resource/\($0.id.uuidString)');font-weight:normal;font-style:normal;}"
        } ?? ""
        let align = ["left", "center", "right", "justify"][min(max(preferences.alignmentRaw, 0), 3)]
        let cssWeight = max(100, min(900, 400 + Int(preferences.fontWeight.rounded() * 100)))
        let safeTitleSpacings = ReaderTypographyLimits.safeTitleSpacings(
            top: preferences.titleTopSpacing,
            bottom: preferences.titleBottomSpacing
        )
        let typography = TypographyParameters(
            fontFace: fontFace,
            family: family,
            size: size,
            cssWeight: cssWeight,
            lineHeight: font.lineHeight + preferences.lineSpacing,
            horizontalPadding: preferences.horizontalPadding,
            align: align,
            wordSpacing: preferences.wordSpacing,
            paragraphSpacing: preferences.paragraphSpacing,
            headIndentCharacters: preferences.headIndentCharacters,
            titleAlign: preferences.titleAlignmentRaw == 1 ? "center" : (preferences.titleAlignmentRaw == 2 ? "right" : "left"),
            titleSize: size + preferences.titleFontSizeOffset,
            titleLineHeight: font.lineHeight + preferences.titleLineSpacing,
            titleTopSpacing: safeTitleSpacings.top,
            titleBottomSpacing: safeTitleSpacings.bottom
        )
        css = Self.makeCSS(
            ink: ink,
            isDark: theme.isDark,
            preservesPublisherStyles: false,
            isFixedLayout: false,
            typography: typography
        )
    }

    static func makeCSS(
        ink: String,
        isDark: Bool,
        preservesPublisherStyles: Bool,
        isFixedLayout: Bool = false,
        typography: TypographyParameters? = nil
    ) -> String {
        let scheme = isDark ? "dark" : "light"
        if isFixedLayout {
            return ":where(html){color-scheme:\(scheme);}:where(body){color:\(ink);}"
        }
        let link = isDark ? "#7AB7FF" : "#1B66C9"
        let border = isDark ? "rgba(255,255,255,0.22)" : "rgba(0,0,0,0.16)"
        let surface = isDark ? "rgba(255,255,255,0.06)" : "rgba(0,0,0,0.04)"
        let codeSurface = isDark ? "rgba(255,255,255,0.09)" : "rgba(0,0,0,0.05)"
        let markSurface = isDark ? "rgba(255,214,10,0.28)" : "rgba(255,214,10,0.38)"
        let mediaRules = "img,svg,video,canvas{max-width:100%;}img{height:auto;}"
        let clearBackgrounds = "section,article,aside,header,footer,main,nav,div,p,span,ul,ol,li,dl,dt,dd,table,thead,tbody,tfoot,tr,td,th,figure,figcaption,h1,h2,h3,h4,h5,h6{background-color:transparent!important;background-image:none!important;}"
        let sharedAccentRules = """
        mark{background:\(markSurface)!important;color:\(ink)!important;}
        body a,body a *{color:\(link)!important;}
        pre,code{color:\(ink)!important;background:\(codeSurface)!important;border-color:\(border)!important;}
        pre{overflow-x:auto;}pre code{background:transparent!important;}
        th{background:\(surface)!important;}
        hr{border-color:\(border)!important;}
        \(mediaRules)
        """
        if preservesPublisherStyles {
            if !isDark {
                return """
                :where(html){color-scheme:light;}
                :where(body){color:\(ink);}
                \(mediaRules)
                """
            }
            return """
            html{color-scheme:dark;background:transparent!important;}
            body{background:transparent!important;color:\(ink)!important;}
            \(clearBackgrounds)
            p,div,span,li,ul,ol,dl,dt,dd,section,article,aside,header,footer,main,nav,blockquote,table,thead,tbody,tfoot,tr,td,th,caption,figure,figcaption,pre,code,em,strong,b,i,u,s,small,sub,sup,cite,q,abbr,ruby,rt,rp,h1,h2,h3,h4,h5,h6{color:inherit!important;border-color:\(border)!important;}
            blockquote{background:\(surface)!important;border-left:3px solid \(border)!important;}
            \(sharedAccentRules)
            """
        }
        guard let typography else {
            return ":where(html){color-scheme:\(scheme);}:where(body){color:\(ink);}"
        }
        return """
        \(typography.fontFace)
        html,body{color-scheme:\(scheme);background:transparent!important;color:\(ink)!important;-webkit-text-size-adjust:100%!important;}
        body{margin:0!important;padding:0 \(typography.horizontalPadding)px!important;font-family:\(typography.family)!important;font-size:\(typography.size)px!important;font-weight:\(typography.cssWeight)!important;line-height:\(typography.lineHeight)px!important;overflow-wrap:break-word;text-align:\(typography.align)!important;}
        \(clearBackgrounds)
        p,div,span,li,blockquote,td,th,caption,dt,dd,figcaption{color:inherit!important;font-size:inherit!important;font-family:inherit!important;line-height:inherit!important;letter-spacing:\(typography.wordSpacing)px!important;}
        p,div,span,li{font-weight:inherit!important;}
        em,strong,b,i,u,s,small,sub,sup,cite,q,abbr,ruby,rt,rp{color:inherit!important;}
        p{margin:0 0 \(typography.paragraphSpacing)px!important;text-indent:\(typography.headIndentCharacters)em!important;}
        h1,h2,h3{text-align:\(typography.titleAlign)!important;color:\(ink)!important;font-family:\(typography.family)!important;font-size:\(typography.titleSize)px!important;line-height:\(typography.titleLineHeight)px!important;margin:\(typography.titleTopSpacing)px 0 \(typography.titleBottomSpacing)px!important;}
        h4,h5,h6{color:\(ink)!important;font-family:\(typography.family)!important;font-size:\(typography.size)px!important;line-height:\(typography.lineHeight)px!important;}
        blockquote{background:\(surface)!important;border-left:3px solid \(border)!important;padding:0.5em 0.9em!important;margin:0.8em 0!important;}
        table{border-collapse:collapse;max-width:100%;}
        td,th{border-color:\(border)!important;}
        \(sharedAccentRules)
        """
    }
}

struct LocalEPUBFootnote: Identifiable {
    let path: String
    let url: URL
    var id: String { path }
}

struct LocalEPUBFootnoteSheet: View {
    let footnote: LocalEPUBFootnote
    let root: URL
    let style: LocalPublicationStyle
    let background: Color
    let onClose: () -> Void
    let onOpenLink: (String) -> Void
    @State private var loaded = false
    @State private var error: String?

    var body: some View {
        if #available(iOS 16, *) {
            content.presentationDetents([.medium, .large])
        } else {
            content
        }
    }

    private var content: some View {
        CompatibleNavigationRoot {
            ZStack {
                background.ignoresSafeArea()
                if let error {
                    VStack(spacing: AppSpacing.compact) {
                        Text(error).multilineTextAlignment(.center)
                        Button("打开原页") { onOpenLink(footnote.path) }
                    }
                    .padding()
                } else {
                    LocalEPUBReader(url: footnote.url, root: root, initialProgression: 0, style: style, navigationRevision: 0,
                        onTap: {}, onPosition: { _ in loaded = true }, onLink: onOpenLink,
                        onError: { error = $0 }, isolatesFootnote: true)
                        .accessibilityHidden(!loaded)
                        .allowsHitTesting(loaded)
                    if !loaded { background.overlay { ProgressView("正在打开脚注…") } }
                }
            }
            .navigationTitle("脚注")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("关闭", action: onClose)
                        .accessibilityIdentifier("local.reader.footnote.close")
                }
            }
        }
    }
}

struct LocalEPUBScrollPosition {
    let progression: Double
    let page: Int
    let totalPages: Int
    let restored: Bool
    let isAtAnchor: Bool
}

struct LocalEPUBReader: UIViewRepresentable {
    let url: URL
    let root: URL
    let initialProgression: Double
    let style: LocalPublicationStyle
    let navigationRevision: Int
    let onTap: () -> Void
    let onPosition: (LocalEPUBScrollPosition) -> Void
    let onLink: (String) -> Void
    let onError: (String) -> Void
    var onFootnote: ((String) -> Void)? = nil
    var footnoteFocusRevision = 0
    var isolatesFootnote = false
    var adaptsWideTables = false
    var onImage: ((LocalEPUBImageReference?, Bool) -> Void)? = nil
    var fixedPageBackground: UIColor? = nil
    var onNavigationReady: ((LocalEPUBReadySignal) -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UIView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        config.allowsInlineMediaPlayback = true
        config.mediaTypesRequiringUserActionForPlayback = .all
        config.setURLSchemeHandler(ReaderFontURLSchemeHandler(), forURLScheme: "mtsk-reader-font")
        config.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "localProgress")
        config.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "localTap")
        config.userContentController.addUserScript(WKUserScript(source: Self.observationScript,
            injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        if onFootnote != nil {
            config.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "localBookLink")
            config.userContentController.addUserScript(WKUserScript(source: Self.bookLinkScript,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
            config.userContentController.addUserScript(WKUserScript(source: Self.wideTableScript,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        }
        if onImage != nil {
            config.userContentController.add(context.coordinator, contentWorld: .defaultClient, name: "localBookImage")
            config.userContentController.addUserScript(WKUserScript(source: Self.bookImageScript,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        }
        if fixedPageBackground != nil {
            config.userContentController.addUserScript(WKUserScript(source: Self.fixedPageScript,
                injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient))
        }
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        view.isOpaque = false
        view.backgroundColor = .clear
        view.scrollView.backgroundColor = .clear
        view.scrollView.contentInsetAdjustmentBehavior = .never
        let fixedSurface = fixedPageBackground.map { LocalEPUBFixedPageSurface(webView: view, loadingBackground: $0) }
        context.coordinator.fixedSurface = fixedSurface
        WKContentRuleListStore.default().compileContentRuleList(forIdentifier: "mtsk-local-publication-offline",
            encodedContentRuleList: #"[{"trigger":{"url-filter":"^https?://"},"action":{"type":"block"}}]"#) {
                [weak view, weak coordinator = context.coordinator] list, error in
                guard let view, let coordinator, view.navigationDelegate === coordinator else { return }
                guard let list else {
                    coordinator.parent.onError("离线阅读配置失败：\(error?.localizedDescription ?? "未知错误")")
                    return
                }
                view.configuration.userContentController.add(list)
                coordinator.isReady = true
                coordinator.loadIfNeeded(view)
            }
        return fixedSurface.map { $0 as UIView } ?? view
    }

    func updateUIView(_ view: UIView, context: Context) {
        let coordinator = context.coordinator
        guard let webView = coordinator.fixedSurface?.webView ?? view as? WKWebView else { return }
        if let fixedPageBackground { coordinator.fixedSurface?.loadingBackground = fixedPageBackground }
        let refocus = coordinator.parent.footnoteFocusRevision != footnoteFocusRevision
        coordinator.parent = self
        coordinator.loadIfNeeded(webView)
        if refocus {
            webView.evaluateJavaScript("globalThis.mtskLocalReading?.footnoteReference?.focus({preventScroll: true})",
                in: nil, in: .defaultClient) { _ in }
        }
    }

    static func dismantleUIView(_ view: UIView, coordinator: Coordinator) {
        coordinator.isReady = false
        guard let view = coordinator.fixedSurface?.webView ?? view as? WKWebView else { return }
        view.navigationDelegate = nil
        view.stopLoading()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "localProgress", contentWorld: .defaultClient)
        view.configuration.userContentController.removeScriptMessageHandler(forName: "localTap", contentWorld: .defaultClient)
        if coordinator.parent.onFootnote != nil {
            view.configuration.userContentController.removeScriptMessageHandler(forName: "localBookLink", contentWorld: .defaultClient)
        }
        if coordinator.parent.onImage != nil {
            view.configuration.userContentController.removeScriptMessageHandler(forName: "localBookImage", contentWorld: .defaultClient)
        }
    }

    fileprivate static let observationScript = #"""
    (() => {
        if (document.head && !document.querySelector('meta[name=viewport]')) {
            const viewport = document.createElementNS('http://www.w3.org/1999/xhtml', 'meta');
            viewport.name = 'viewport';
            viewport.content = 'width=device-width,initial-scale=1';
            document.head.appendChild(viewport);
        }
        // Some publications leave their media controls to scripts that are
        // disabled for offline reading. Expose WebKit's built-in controls.
        for (const media of document.querySelectorAll('audio, video')) {
            media.removeAttribute('autoplay');
            media.setAttribute('controls', '');
            if (media.localName === 'video') media.setAttribute('playsinline', '');
        }
        function epubTypes(element) {
            const value = element.getAttributeNS('http://www.idpf.org/2007/ops', 'type')
                ?? element.getAttribute('epub:type') ?? '';
            return value.split(/\s+/);
        }
        function roles(element) {
            return (element.getAttribute('role') ?? '').split(/\s+/);
        }
        const reading = {
            revision: 0,
            isNoteReference(link) {
                return epubTypes(link).includes('noteref') || roles(link).includes('doc-noteref');
            },
            isolateFootnote(anchor) {
                const body = document.body;
                if (!anchor || !body?.contains(anchor) || anchor === body) return false;
                let note = anchor.matches('a:empty') ? anchor.closest('p,li,dd,aside') ?? anchor : anchor;
                for (let target = anchor; target !== body; target = target.parentElement) {
                    if (epubTypes(target).some(type => type === 'footnote' || type === 'endnote' || type === 'rearnote') ||
                        roles(target).some(role => role === 'doc-footnote' || role === 'doc-endnote')) {
                        note = target;
                        break;
                    }
                }
                // Leave the note in its author-styled ancestors and keep its original base URL.
                for (let branch = note; branch !== body; branch = branch.parentElement) {
                    for (const sibling of Array.from(branch.parentElement.childNodes)) {
                        if (sibling === branch) continue;
                        if (sibling.style) sibling.style.setProperty('display', 'none', 'important');
                        else if (sibling.nodeType === Node.TEXT_NODE) sibling.remove();
                    }
                    branch.removeAttribute('hidden');
                    if (branch.getAttribute('aria-hidden') === 'true') branch.removeAttribute('aria-hidden');
                    if (getComputedStyle(branch).display === 'none')
                        branch.style.setProperty('display', 'block', 'important');
                    if (getComputedStyle(branch).visibility === 'hidden')
                        branch.style.setProperty('visibility', 'visible', 'important');
                }
                this.noteIsolated = true;
                return true;
            },
            metrics() {
                if (this.fixedLayout) {
                    return { revision: this.revision, progress: 0, total: 1, page: 0, isAtAnchor: !!this.anchor };
                }
                const surface = document.scrollingElement || document.documentElement;
                const height = Math.max(0, surface.scrollHeight - innerHeight);
                const total = Math.max(1, Math.ceil(surface.scrollHeight / Math.max(1, innerHeight)));
                const progress = height > 0 ? Math.min(1, Math.max(0, scrollY / height)) : 0;
                const isAtAnchor = !!this.anchor?.isConnected &&
                    Math.abs(this.anchor.getBoundingClientRect().top - this.anchorTop) <= 2;
                return { revision: this.revision, progress, total, isAtAnchor, page: Math.round(progress * (total - 1)) };
            }
        };
        globalThis.mtskLocalReading = reading;
        function report() {
            if (!reading.revision || reading.restoring || reading.fixedLayout) return;
            const metrics = reading.metrics();
            reading.lastReportedAtAnchor = metrics.isAtAnchor;
            window.webkit.messageHandlers.localProgress.postMessage(metrics);
        }
        reading.report = report;
        function reportLayout() {
            reading.resizeWideTables?.();
            report();
        }
        let start;
        addEventListener('touchstart', event => {
            const touch = event.touches[0];
            start = touch ? { x: touch.clientX, y: touch.clientY, time: Date.now() } : null;
        }, { passive: true });
        addEventListener('touchend', event => {
            const touch = event.changedTouches[0], origin = start;
            start = null;
            report();
            if (!origin || !touch || Date.now() - origin.time > 350 ||
                Math.hypot(touch.clientX - origin.x, touch.clientY - origin.y) > 12) return;
            if (event.target.closest?.('a,button,input,textarea,select,video,audio') || reading.previewImageForTarget?.(event.target) ||
                String(getSelection()).length) return;
            if (touch.clientX >= innerWidth * 0.2 && touch.clientX <= innerWidth * 0.8)
                window.webkit.messageHandlers.localTap.postMessage(true);
        }, { passive: true });
        let timer;
        addEventListener('scroll', () => {
            clearTimeout(timer);
            timer = setTimeout(report, 150);
        }, { passive: true });
        addEventListener('resize', reportLayout);
        new ResizeObserver(reportLayout).observe(document.documentElement);
    })();
    """#

    private static let fixedPageScript = #"""
    globalThis.mtskLocalReading.prepareFixedCanvas = () => {
        function size(width, height) {
            // WebKit caps numeric viewport dimensions at 10,000 CSS pixels.
            return Number.isFinite(width) && Number.isFinite(height) &&
                width > 0 && height > 0 && width <= 10000 && height <= 10000 ? { width, height } : null;
        }
        const root = document.documentElement;
        if (root.localName === 'svg' && root.namespaceURI === 'http://www.w3.org/2000/svg') {
            const box = root.getAttribute('viewBox')?.trim().split(/[\s,]+/).map(Number);
            const canvas = box?.length === 4 && box.every(Number.isFinite) ? size(box[2], box[3]) : null;
            if (canvas) {
                root.setAttribute('width', '100%');
                root.setAttribute('height', '100%');
            }
            return canvas ?? {};
        }
        if (!document.head) return {};
        const [viewport, ...additionalViewports] = document.head.querySelectorAll('meta[name="viewport" i]');
        if (!viewport) return {};
        const dimensions = {};
        for (const match of viewport.content.matchAll(/(?:^|[,\s;])(width|height)\s*=\s*([^,\s;]+)/gi)) {
            dimensions[match[1].toLowerCase()] ??= Number(match[2]);
        }
        const canvas = size(dimensions.width, dimensions.height);
        const width = canvas?.width ?? 'device-width';
        const height = canvas?.height ?? 'device-height';
        for (const additional of additionalViewports) additional.remove();
        viewport.content = "width=" + width + ",height=" + height + ",initial-scale=1,minimum-scale=1,maximum-scale=1";
        return canvas ?? {};
    };
    """#

    private static let bookLinkScript = """
    document.addEventListener('click', event => {
        if (event.defaultPrevented || event.button > 0) return;
        const link = event.target.closest?.('a');
        const reading = globalThis.mtskLocalReading;
        if (!link || !reading) return;
        const href = link.getAttribute('href') ?? link.getAttributeNS('http://www.w3.org/1999/xlink', 'href');
        if (href === null) return;
        let destination;
        try { destination = new URL(href, link.baseURI); }
        catch { return; }
        if (destination.protocol !== 'file:') return;
        event.preventDefault();
        const isFootnote = !!destination.hash && reading.isNoteReference(link);
        if (isFootnote) reading.footnoteReference = link;
        window.webkit.messageHandlers.localBookLink.postMessage({
            url: destination.href, isFootnote, position: reading.metrics()
        });
    }, true);
    """

    private static let bookImageScript = """
    (() => {
        const reading = globalThis.mtskLocalReading;
        function previewImageForTarget(target) {
            const image = target.closest?.('img,image');
            if (!image || image.closest('a,button,input,textarea,select,video,audio,[contenteditable=true]')) return null;
            const svg = image.namespaceURI === 'http://www.w3.org/2000/svg';
            const href = svg ? image.getAttribute('href') || image.getAttributeNS('http://www.w3.org/1999/xlink', 'href')
                : image.currentSrc || image.getAttribute('src');
            if (!href) return null;
            try {
                const url = new URL(href, image.baseURI);
                return url.protocol === 'file:' ? { image, url } : null;
            } catch {
                return null;
            }
        }
        reading.previewImageForTarget = previewImageForTarget;
        document.addEventListener('click', event => {
            if (event.defaultPrevented || event.button > 0 || reading.restoring ||
                !reading.revision || String(getSelection()).length) return;
            const target = previewImageForTarget(event.target);
            if (!target) return;
            const { image, url } = target;
            const bounds = image.getBoundingClientRect();
            const visibleWidth = Math.min(innerWidth, bounds.right) - Math.max(0, bounds.left);
            const visibleHeight = Math.min(innerHeight, bounds.bottom) - Math.max(0, bounds.top);
            const alt = image.getAttribute('alt') || image.getAttribute('aria-label') ||
                image.closest('figure')?.querySelector('figcaption')?.textContent || '';
            event.preventDefault();
            window.webkit.messageHandlers.localBookImage.postMessage({
                url: url.href, alt: alt.trim(), fillsViewport: visibleWidth >= innerWidth * 0.8 && visibleHeight >= innerHeight * 0.8,
                position: reading.metrics()
            });
        }, true);
    })();
    """

    private static let wideTableScript = #"""
    (() => {
        const reading = globalThis.mtskLocalReading;
        const html = 'http://www.w3.org/1999/xhtml';
        let refreshTables;
        reading.prepareWideTables = label => {
            if (refreshTables) {
                refreshTables();
                return;
            }
            const tables = Array.from(document.getElementsByTagNameNS(html, 'table'))
                .filter(table => !table.parentElement.closest('table'));
            if (!tables.length) return;
            const wrappers = new Map();
            let viewportWidth, viewportHeight;
            const pixels = value => parseFloat(value) || 0;

            function measure(table) {
                const parent = table.parentElement;
                const style = getComputedStyle(parent);
                const bounds = parent.getBoundingClientRect();
                const left = pixels(style.paddingLeft), right = pixels(style.paddingRight);
                const contentWidth = parent.clientWidth - left - right;
                const viewportSpace = style.direction === 'rtl'
                    ? bounds.right - right - pixels(style.borderRightWidth)
                    : viewportWidth - bounds.left - left - pixels(style.borderLeftWidth);
                const available = Math.floor(Math.min(contentWidth, viewportSpace));
                const width = table.getBoundingClientRect().width;
                const margins = getComputedStyle(table);
                const occupied = width + Math.max(0, pixels(margins.marginLeft)) + Math.max(0, pixels(margins.marginRight));
                if (width <= 0 || available <= 0 || occupied <= available + 1) return null;
                for (let ancestor = parent; ancestor && ancestor !== document.body; ancestor = ancestor.parentElement) {
                    if (/^(auto|scroll)$/.test(getComputedStyle(ancestor).overflowX)
                        && ancestor.scrollWidth > ancestor.clientWidth + 1) return null;
                }
                return { table, width, available };
            }

            const sizing = document.createElementNS(html, 'style');
            sizing.textContent = 'mtsk-table-scroll > table { min-width:var(--mtsk-author-table-width)!important; }';
            document.head?.appendChild(sizing);
            refreshTables = () => {
                viewportWidth = document.documentElement.clientWidth;
                viewportHeight = innerHeight;
                if (viewportWidth <= 0) return;
                const anchor = !reading.restoring && reading.lastReportedAtAnchor ? reading.anchor : null;
                const focused = document.activeElement;
                const offsets = new Map();
                // Measure in the publisher's original hierarchy before deciding which tables need scrolling.
                for (const [table, wrapper] of wrappers) {
                    offsets.set(table, wrapper.scrollLeft);
                    wrapper.replaceWith(table);
                }
                wrappers.clear();
                const wideTables = tables.map(measure).filter(Boolean);
                for (const { table, width, available } of wideTables) {
                    const wrapper = document.createElementNS(html, 'mtsk-table-scroll');
                    wrapper.style.cssText = 'display:block;box-sizing:border-box;min-width:0;width:100%;overflow-x:auto';
                    wrapper.style.maxWidth = `${available}px`;
                    wrapper.style.setProperty('--mtsk-author-table-width', `${width}px`);
                    wrapper.setAttribute('role', 'region');
                    wrapper.setAttribute('aria-label', table.caption?.textContent.trim() || label);
                    wrapper.tabIndex = 0;
                    table.replaceWith(wrapper);
                    wrapper.appendChild(table);
                    wrappers.set(table, wrapper);
                }
                for (const [table, wrapper] of wrappers) wrapper.scrollLeft = offsets.get(table) ?? 0;
                if (focused !== document.activeElement) focused?.focus({ preventScroll: true });
                if (anchor?.isConnected) {
                    scrollTo(scrollX, scrollY + anchor.getBoundingClientRect().top - reading.anchorTop);
                    reading.anchorTop = anchor.getBoundingClientRect().top;
                }
            };
            reading.resizeWideTables = () => {
                if (document.documentElement.clientWidth !== viewportWidth || innerHeight !== viewportHeight) refreshTables();
            };
            let scheduled = false;
            function refreshAfterLoad() {
                if (scheduled) return;
                scheduled = true;
                requestAnimationFrame(() => {
                    scheduled = false;
                    refreshTables();
                    reading.report();
                });
            }
            document.fonts?.addEventListener('loadingdone', refreshAfterLoad);
            document.addEventListener('load', event => {
                if (event.target.closest?.('table')) refreshAfterLoad();
            }, true);
            refreshTables();
        };
    })();
    """#

    final class Coordinator: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
        private struct Request: Equatable {
            let document: URL
            let fragment: String?
            let revision: Int

            init(url: URL, revision: Int) {
                var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
                fragment = components?.fragment
                components?.fragment = nil
                components?.query = nil
                document = components?.url ?? url
                self.revision = revision
            }
        }

        var parent: LocalEPUBReader
        var isReady = false
        weak var fixedSurface: LocalEPUBFixedPageSurface?
        private var request: Request?
        private var navigation: WKNavigation?
        private var appliedStyle: LocalPublicationStyle?
        private var positionRevision = 0
        private var restoredRevision: Int?

        init(_ parent: LocalEPUBReader) { self.parent = parent }

        func loadIfNeeded(_ view: WKWebView) {
            guard isReady else { return }
            let next = Request(url: parent.url, revision: parent.navigationRevision)
            let previous = request
            request = next
            if previous?.document != next.document {
                positionRevision += 1
                restoredRevision = nil
                appliedStyle = nil
                view.stopLoading()
                fixedSurface?.beginPageLoad()
                navigation = view.loadFileURL(next.document, allowingReadAccessTo: parent.root)
            } else if navigation == nil, previous != next || appliedStyle != parent.style {
                applyPosition(view, request: next, preservePosition: previous == next)
            }
        }

        private func applyPosition(_ view: WKWebView, request: Request, preservePosition: Bool) {
            positionRevision += 1
            let revision = positionRevision
            restoredRevision = nil
            appliedStyle = parent.style
            let arguments: [String: Any] = [
                "revision": revision, "fragment": request.fragment ?? "", "css": parent.style.css,
                "progression": parent.initialProgression, "preservePosition": preservePosition,
                "isolatesFootnote": parent.isolatesFootnote, "adaptsWideTables": parent.adaptsWideTables,
                "fixedLayout": fixedSurface != nil,
                "tableScrollLabel": String(localized: "可横向滚动的表格")
            ]
            view.callAsyncJavaScript(LocalEPUBReadinessBridge.applyPositionScript, arguments: arguments, in: nil, in: .defaultClient) { [weak self] result in
                guard let self, self.isReady, self.positionRevision == revision else { return }
                switch result {
                case .success(let metrics):
                    if self.parent.isolatesFootnote && !(metrics is [String: Any]) {
                        self.parent.onError("书中找不到这条脚注。")
                        return
                    }
                    let payload = metrics as? [String: Any]
                    let signal = LocalEPUBReadinessBridge.makeReadySignal(
                        from: payload,
                        navigationRevision: request.revision,
                        documentURL: request.document,
                        fragment: request.fragment
                    )
                    if let fixedSurface = self.fixedSurface,
                       LocalEPUBReadinessPolicy.evaluate(signal) == .ready {
                        let coordinates = payload?["canvas"] as? [String: Any]
                        let size: CGSize?
                        if let width = coordinates?["width"] as? Double, let height = coordinates?["height"] as? Double,
                           width.isFinite, height.isFinite, width > 0, height > 0 {
                            size = CGSize(width: width, height: height)
                        } else { size = nil }
                        fixedSurface.showPage(canvas: size, resetZoom: !preservePosition)
                    }
                    self.restoredRevision = revision
                    self.publishPosition(metrics, restored: true)
                    self.parent.onNavigationReady?(signal)
                case .failure(let error):
                    self.parent.onError("阅读位置无法恢复：\(error.localizedDescription)")
                }
            }
        }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard isReady, message.frameInfo.isMainFrame else { return }
            if message.name == "localTap" {
                parent.onTap()
            } else if message.name == "localProgress" {
                publishPosition(message.body, restored: false)
            } else if message.name == "localBookImage", let onImage = parent.onImage,
                      let data = message.body as? [String: Any], let position = data["position"] as? [String: Any],
                      let restoredRevision, position["revision"] as? Int == restoredRevision,
                      let value = data["url"] as? String, let url = URL(string: value) {
                let image = relativeBookLink(url).flatMap {
                    LocalEPUBImageReference(path: $0, root: parent.root, alternativeText: data["alt"] as? String ?? "")
                }
                publishPosition(position, restored: false)
                onImage(image, data["fillsViewport"] as? Bool == true)
            } else if message.name == "localBookLink", let link = message.body as? [String: Any],
                      let value = link["url"] as? String, let url = URL(string: value), let path = relativeBookLink(url) {
                if let position = link["position"] { publishPosition(position, restored: false) }
                if link["isFootnote"] as? Bool == true { parent.onFootnote?(path) }
                else { parent.onLink(path) }
            }
        }

        private func publishPosition(_ value: Any, restored: Bool) {
            guard let restoredRevision, let metrics = value as? [String: Any],
                  metrics["revision"] as? Int == restoredRevision,
                  let progress = metrics["progress"] as? Double, progress.isFinite,
                  let page = metrics["page"] as? Int, let total = metrics["total"] as? Int, total > 0 else { return }
            parent.onPosition(LocalEPUBScrollPosition(progression: min(max(progress, 0), 1),
                page: min(max(page, 0), total - 1), totalPages: total,
                restored: restored, isAtAnchor: metrics["isAtAnchor"] as? Bool == true))
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            guard navigation === self.navigation, let request else { return }
            self.navigation = nil
            applyPosition(webView, request: request, preservePosition: false)
        }

        func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                     decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
            guard let url = action.request.url, let path = relativeBookLink(url) else {
                decisionHandler(.cancel)
                return
            }
            if action.navigationType == .linkActivated, action.targetFrame?.isMainFrame != false {
                decisionHandler(.cancel)
                parent.onLink(path)
            } else {
                decisionHandler(.allow)
            }
        }

        private func relativeBookLink(_ url: URL) -> String? {
            guard url.isFileURL else { return nil }
            let prefix = parent.root.standardizedFileURL.resolvingSymlinksInPath().path + "/"
            let path = url.standardizedFileURL.resolvingSymlinksInPath().path
            guard path.hasPrefix(prefix) else { return nil }
            let relative = String(path.dropFirst(prefix.count))
            let encoded = relative.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.subtracting(CharacterSet(charactersIn: "%#?"))) ?? relative
            let fragment = URLComponents(url: url, resolvingAgainstBaseURL: true)?.percentEncodedFragment
            return encoded + (fragment.map { "#" + $0 } ?? "")
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            guard navigation === self.navigation else { return }
            self.navigation = nil
            let failure = error as NSError
            guard failure.domain != NSURLErrorDomain || failure.code != NSURLErrorCancelled else { return }
            parent.onError("章节打开失败：\(error.localizedDescription)")
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            self.webView(webView, didFail: navigation, withError: error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            parent.onError("阅读页面已释放，轻点重试。")
        }
    }
}

enum LocalEPUBReadinessBridge {
    static var observationScript: String { LocalEPUBReader.observationScript }

    static let applyPositionScript = #"""
        const reading = globalThis.mtskLocalReading;
        reading.revision = revision;
        reading.restoring = true;
        reading.fixedLayout = fixedLayout;
        const html = 'http://www.w3.org/1999/xhtml';
        if (document.head) {
            if (!reading.style) {
                reading.style = document.createElementNS(html, 'style');
                document.head.appendChild(reading.style);
            }
            reading.style.textContent = css;
        }
        const target = fragment ? document.getElementById(fragment) || document.getElementsByName?.(fragment)?.[0] : null;
        function isElementVisible(el) {
            if (!el) return false;
            let current = el;
            while (current && current.nodeType === 1) {
                const style = getComputedStyle(current);
                if (style.display === 'none' || style.visibility === 'hidden' || parseFloat(style.opacity) === 0) return false;
                if (current === document.documentElement) break;
                current = current.parentElement;
            }
            return true;
        }
        function isExternalBlockedImageURL(raw) {
            if (!raw) return false;
            try {
                const resolved = new URL(raw, document.baseURI);
                return resolved.protocol === 'http:' || resolved.protocol === 'https:';
            } catch (_) {
                return false;
            }
        }
        function measureDocumentVisibleTextLength() {
            const body = document.body;
            if (!body) return 0;
            if (typeof body.innerText === 'string') {
                return body.innerText.replace(/\s+/g, '').length;
            }
            let count = 0;
            const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT);
            let node;
            while ((node = walker.nextNode())) {
                const parent = node.parentElement;
                if (!parent) continue;
                const tag = parent.localName?.toLowerCase() || '';
                if (tag === 'style' || tag === 'script' || tag === 'title' || tag === 'noscript' || tag === 'template') continue;
                if (!isElementVisible(parent)) continue;
                count += (node.nodeValue || '').replace(/\s+/g, '').length;
                if (count > 0) break;
            }
            return count;
        }
        function rectIntersectsViewport(rect, viewportWidth, viewportHeight) {
            if (!rect || rect.width <= 0 || rect.height <= 0) return false;
            return rect.bottom > 0 && rect.top < viewportHeight && rect.right > 0 && rect.left < viewportWidth;
        }
        function measureViewportVisibleTextLength() {
            const body = document.body;
            if (!body) return 0;
            const viewportWidth = innerWidth || document.documentElement?.clientWidth || 0;
            const viewportHeight = innerHeight || document.documentElement?.clientHeight || 0;
            if (viewportWidth <= 0 || viewportHeight <= 0) return 0;
            let count = 0;
            const walker = document.createTreeWalker(body, NodeFilter.SHOW_TEXT);
            const range = document.createRange();
            let node;
            while ((node = walker.nextNode())) {
                const text = (node.nodeValue || '').replace(/\s+/g, '');
                if (!text.length) continue;
                const parent = node.parentElement;
                if (!parent) continue;
                const tag = parent.localName?.toLowerCase() || '';
                if (tag === 'style' || tag === 'script' || tag === 'title' || tag === 'noscript' || tag === 'template') continue;
                if (!isElementVisible(parent)) continue;
                range.selectNodeContents(node);
                const rects = range.getClientRects();
                let visibleInViewport = false;
                for (let i = 0; i < rects.length; i += 1) {
                    if (rectIntersectsViewport(rects[i], viewportWidth, viewportHeight)) {
                        visibleInViewport = true;
                        break;
                    }
                }
                if (!visibleInViewport && rects.length === 0) {
                    visibleInViewport = rectIntersectsViewport(range.getBoundingClientRect(), viewportWidth, viewportHeight);
                }
                if (visibleInViewport) {
                    count += text.length;
                    break;
                }
            }
            return count;
        }
        function collectAllVisibleImages() {
            const seen = new Set();
            const list = [];
            const htmlImgs = document.querySelectorAll('img');
            for (const el of htmlImgs) {
                const src = el.getAttribute('src') || el.currentSrc || '';
                if (isExternalBlockedImageURL(src)) continue;
                if (!seen.has(el) && isElementVisible(el)) {
                    seen.add(el);
                    list.push({ el, kind: 'html' });
                }
            }
            const svgNS = document.getElementsByTagNameNS ? Array.from(document.getElementsByTagNameNS('http://www.w3.org/2000/svg', 'image')) : [];
            const svgQuery = Array.from(document.querySelectorAll('image'));
            for (const el of svgNS.concat(svgQuery)) {
                const rawHref = el.getAttribute('href')
                    || el.getAttributeNS?.('http://www.w3.org/1999/xlink', 'href')
                    || el.getAttribute('xlink:href')
                    || '';
                if (isExternalBlockedImageURL(rawHref)) continue;
                if (!seen.has(el) && isElementVisible(el)) {
                    seen.add(el);
                    list.push({ el, kind: 'svg' });
                }
            }
            return list;
        }
        function waitForSingleImage(entry) {
            if (entry.kind === 'html') {
                const img = entry.el;
                if (img.complete) {
                    if (img.naturalWidth > 0 && img.naturalHeight > 0) {
                        return (img.decode ? img.decode().catch(() => {}) : Promise.resolve()).then(() => img.naturalWidth > 0 && img.naturalHeight > 0);
                    }
                    return Promise.resolve(false);
                }
                return new Promise(resolve => {
                    const finish = () => {
                        img.removeEventListener('load', finish);
                        img.removeEventListener('error', finish);
                        const ok = img.complete && img.naturalWidth > 0 && img.naturalHeight > 0;
                        if (ok && img.decode) {
                            img.decode().catch(() => {}).finally(() => resolve(img.naturalWidth > 0 && img.naturalHeight > 0));
                        } else {
                            resolve(ok);
                        }
                    };
                    img.addEventListener('load', finish, { once: true });
                    img.addEventListener('error', finish, { once: true });
                });
            }
            const svgImg = entry.el;
            const rawHref = svgImg.getAttribute('href')
                || svgImg.getAttributeNS?.('http://www.w3.org/1999/xlink', 'href')
                || svgImg.getAttribute('xlink:href')
                || '';
            if (!rawHref) {
                const rect = svgImg.getBoundingClientRect();
                return Promise.resolve(rect.width > 0 && rect.height > 0);
            }
            let resolvedURL = rawHref;
            try { resolvedURL = new URL(rawHref, document.baseURI).href; } catch (_) {}
            return new Promise(resolve => {
                const probe = new Image();
                let settled = false;
                const done = ok => {
                    if (settled) return;
                    settled = true;
                    probe.onload = null;
                    probe.onerror = null;
                    resolve(ok);
                };
                probe.onload = () => {
                    const ok = probe.naturalWidth > 0 && probe.naturalHeight > 0;
                    if (ok && probe.decode) {
                        probe.decode().catch(() => {}).finally(() => done(probe.naturalWidth > 0 && probe.naturalHeight > 0));
                    } else {
                        done(ok);
                    }
                };
                probe.onerror = () => done(false);
                probe.src = resolvedURL;
                if (probe.complete && probe.naturalWidth > 0 && probe.naturalHeight > 0) {
                    if (probe.decode) {
                        probe.decode().catch(() => {}).finally(() => done(probe.naturalWidth > 0 && probe.naturalHeight > 0));
                    } else {
                        done(true);
                    }
                }
            });
        }
        async function settleTargetImages(entries) {
            if (entries.length === 0) {
                return { totalCount: 0, loadedCount: 0, failedCount: 0, pendingCount: 0, timedOut: false };
            }
            let settledCount = 0;
            let loadedCount = 0;
            let failedCount = 0;
            let timedOut = false;
            const checks = entries.map(entry =>
                waitForSingleImage(entry).then(ok => {
                    settledCount += 1;
                    if (ok) loadedCount += 1;
                    else failedCount += 1;
                }, () => {
                    settledCount += 1;
                    failedCount += 1;
                })
            );
            let timer = null;
            await Promise.race([
                Promise.all(checks),
                new Promise(resolve => {
                    timer = setTimeout(() => {
                        timedOut = true;
                        resolve();
                    }, 4000);
                })
            ]);
            if (timer !== null) clearTimeout(timer);
            const pendingCount = Math.max(0, entries.length - settledCount);
            return { totalCount: entries.length, loadedCount, failedCount, pendingCount, timedOut };
        }
        function evaluateReadiness(imageState, visibleTextLength) {
            const hasViewportText = visibleTextLength > 0;
            const contentKind = imageState.totalCount === 0
                ? 'textOnly'
                : (hasViewportText ? 'mixed' : 'imageOnly');
            const hasVisibleImage = imageState.loadedCount > 0;
            const targetImagesReady = imageState.totalCount === 0
                ? true
                : (imageState.timedOut
                    ? false
                    : (hasViewportText ? imageState.pendingCount === 0 : hasVisibleImage));
            let failureReason = null;
            if (imageState.timedOut) {
                failureReason = '页面图片加载超时，请重试或返回目录';
            } else if (imageState.totalCount > 0 && !hasViewportText && !hasVisibleImage) {
                failureReason = '图片加载失败或已损坏，请重试或返回目录';
            }
            return {
                contentKind,
                hasViewportText,
                hasVisibleImage,
                targetImagesReady,
                timedOut: imageState.timedOut,
                failedImageCount: imageState.failedCount,
                failureReason
            };
        }
        const documentTextLength = measureDocumentVisibleTextLength();
        const allImages = collectAllVisibleImages();
        if (fixedLayout) {
            const imageState = await settleTargetImages(allImages);
            if (reading.revision !== revision) return null;
            reading.pageCanvas = reading.prepareFixedCanvas();
            await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
            if (reading.revision !== revision) return null;
            const readiness = evaluateReadiness(imageState, documentTextLength);
            reading.anchor = target;
            reading.restoring = false;
            return { ...reading.metrics(), canvas: reading.pageCanvas, ...readiness };
        }
        const ratio = preservePosition ? reading.metrics().progress : progression;
        if (isolatesFootnote && !reading.noteIsolated && !reading.isolateFootnote(target)) return null;
        await document.fonts?.ready;
        if (reading.revision !== revision) return null;
        if (adaptsWideTables) reading.prepareWideTables(tableScrollLabel);
        const anchor = !preservePosition && !isolatesFootnote ? target : null;
        if (anchor) {
            anchor.scrollIntoView();
        } else {
            const surface = document.scrollingElement || document.documentElement;
            scrollTo(0, Math.max(0, surface.scrollHeight - innerHeight) * Math.min(1, Math.max(0, ratio)));
        }
        await new Promise(resolve => requestAnimationFrame(resolve));
        if (reading.revision !== revision) return null;
        let targetImages = allImages.filter(entry => {
            if (anchor && anchor.contains(entry.el)) return true;
            const rect = entry.el.getBoundingClientRect();
            if (entry.el.loading === 'lazy' && rect.top >= innerHeight) return false;
            return rect.bottom >= -innerHeight * 0.1 && rect.top <= innerHeight * 1.05;
        });
        if (documentTextLength === 0 && targetImages.length === 0 && allImages.length > 0) {
            targetImages = allImages;
        }
        const imageState = await settleTargetImages(targetImages.length > 0 ? targetImages : (documentTextLength === 0 ? allImages : []));
        if (reading.revision !== revision) return null;
        if (anchor) {
            anchor.scrollIntoView();
        } else if (!preservePosition && ratio > 0) {
            const surface = document.scrollingElement || document.documentElement;
            scrollTo(0, Math.max(0, surface.scrollHeight - innerHeight) * Math.min(1, Math.max(0, ratio)));
        }
        await new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
        if (reading.revision !== revision) return null;
        const viewportTextLength = measureViewportVisibleTextLength();
        const readiness = evaluateReadiness(imageState, viewportTextLength);
        if (!preservePosition) {
            reading.anchor = anchor;
            reading.anchorTop = anchor?.getBoundingClientRect().top;
        }
        const metrics = reading.metrics();
        reading.lastReportedAtAnchor = metrics.isAtAnchor;
        reading.restoring = false;
        return { ...metrics, ...readiness };
        """#

    static func makeReadySignal(
        from payload: [String: Any]?,
        navigationRevision: Int,
        documentURL: URL,
        fragment: String?
    ) -> LocalEPUBReadySignal {
        let kindRaw = payload?["contentKind"] as? String ?? "textOnly"
        let contentKind = LocalEPUBChapterContentKind(rawValue: kindRaw) ?? .textOnly
        let hasViewportText = payload?["hasViewportText"] as? Bool
        let hasVisibleImage = payload?["hasVisibleImage"] as? Bool == true
        let targetImagesReady = payload?["targetImagesReady"] as? Bool ?? true
        let timedOut = payload?["timedOut"] as? Bool == true
        let failedImageCount = payload?["failedImageCount"] as? Int ?? 0
        let failureReason = payload?["failureReason"] as? String
        return LocalEPUBReadySignal(
            navigationRevision: navigationRevision,
            documentURL: documentURL,
            fragment: fragment,
            contentKind: contentKind,
            hasVisibleImage: hasVisibleImage,
            targetImagesReady: targetImagesReady,
            timedOut: timedOut,
            failedImageCount: failedImageCount,
            failureReason: failureReason,
            hasViewportText: hasViewportText
        )
    }
}

enum LocalEPUBChapterContentKind: String, Equatable {
    case textOnly
    case mixed
    case imageOnly
}

struct LocalEPUBReadySignal: Equatable {
    let navigationRevision: Int
    let documentURL: URL
    let fragment: String?
    let contentKind: LocalEPUBChapterContentKind
    let hasViewportText: Bool
    let hasVisibleImage: Bool
    let targetImagesReady: Bool
    let timedOut: Bool
    let failedImageCount: Int
    let failureReason: String?

    init(
        navigationRevision: Int,
        documentURL: URL,
        fragment: String?,
        contentKind: LocalEPUBChapterContentKind = .textOnly,
        hasVisibleImage: Bool,
        targetImagesReady: Bool = true,
        timedOut: Bool = false,
        failedImageCount: Int = 0,
        failureReason: String? = nil,
        hasViewportText: Bool? = nil
    ) {
        self.navigationRevision = navigationRevision
        self.documentURL = documentURL
        self.fragment = fragment
        self.contentKind = contentKind
        self.hasViewportText = hasViewportText ?? (contentKind != .imageOnly)
        self.hasVisibleImage = hasVisibleImage
        self.targetImagesReady = targetImagesReady
        self.timedOut = timedOut
        self.failedImageCount = failedImageCount
        self.failureReason = failureReason
    }
}

enum LocalEPUBReadinessPolicy {
    enum Outcome: Equatable {
        case ready
        case failed(String)
    }

    static func evaluate(_ signal: LocalEPUBReadySignal) -> Outcome {
        if signal.timedOut {
            return .failed(signal.failureReason ?? "页面内容加载超时，请重试或返回目录")
        }
        if !signal.hasViewportText, signal.failedImageCount > 0, !signal.hasVisibleImage {
            return .failed(signal.failureReason ?? "图片内容未能正常显示，请重试或返回目录")
        }
        switch signal.contentKind {
        case .textOnly:
            return .ready
        case .imageOnly:
            guard signal.hasVisibleImage, signal.targetImagesReady else {
                return .failed(signal.failureReason ?? "图片内容未能正常显示，请重试或返回目录")
            }
            return .ready
        case .mixed:
            guard signal.targetImagesReady else {
                return .failed(signal.failureReason ?? "图文内容加载未完成，请重试或返回目录")
            }
            return .ready
        }
    }
}
