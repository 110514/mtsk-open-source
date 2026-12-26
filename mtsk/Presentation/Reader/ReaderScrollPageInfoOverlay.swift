//
//  ReaderScrollPageInfoOverlay.swift
//  mtsk
//
//  连续滚动模式与排版实时预览共用的 SwiftUI 页眉/页脚覆盖层。
//  与 UIKit 分页内核（MTSKReadPageViewController）共用同一套 ReaderViewportLayout、
//  ReaderPageHeaderStyle、ReaderPageFooterStyle 与 ReaderPageBarLayoutSolver，
//  确保分页、滚动和预览 1:1 一致。
//

import SwiftUI
import UIKit

struct ReaderScrollPageInfoOverlay: View {
    let chapterTitle: String
    let visibility: ReaderPageInfoVisibility
    let widgetInsets: ReaderPageWidgetInsets
    let snapshot: ReaderPageInfoSnapshot
    let safeAreaInsets: UIEdgeInsets
    let fontSize: CGFloat
    let textColor: Color
    let viewportLayout: ReaderViewportLayout?
    let ignoresSafeArea: Bool
    let showsAccessibilityIdentifiers: Bool
    /// 书名（「书名（每章首页）」模块）；为空时该模块不显示。
    let bookTitle: String
    let chapterPageText: String
    let chapterProgressText: String
    let bookProgressText: String
    /// 全书页码文案（估算就绪后才有值；nil 时该模块不显示）。
    let bookPageText: String?
    /// 当前页是否章节首页：决定书名模块显示与首页隐藏章节标题。
    let isChapterFirstPage: Bool

    init(
        chapterTitle: String,
        chapterPageText: String,
        bookProgressText: String,
        visibility: ReaderPageInfoVisibility,
        widgetInsets: ReaderPageWidgetInsets,
        snapshot: ReaderPageInfoSnapshot,
        safeAreaInsets: UIEdgeInsets,
        fontSize: CGFloat = 20,
        textColor: Color,
        viewportLayout: ReaderViewportLayout? = nil,
        ignoresSafeArea: Bool = true,
        showsAccessibilityIdentifiers: Bool = true,
        chapterProgressText: String = "",
        bookTitle: String = "",
        bookPageText: String? = nil,
        isChapterFirstPage: Bool = true
    ) {
        self.chapterTitle = chapterTitle
        self.chapterPageText = chapterPageText
        self.bookProgressText = bookProgressText
        self.visibility = visibility
        self.widgetInsets = widgetInsets
        self.snapshot = snapshot
        self.safeAreaInsets = safeAreaInsets
        self.fontSize = fontSize
        self.textColor = textColor
        self.viewportLayout = viewportLayout
        self.ignoresSafeArea = ignoresSafeArea
        self.showsAccessibilityIdentifiers = showsAccessibilityIdentifiers
        self.chapterProgressText = chapterProgressText
        self.bookTitle = bookTitle
        self.bookPageText = bookPageText
        self.isChapterFirstPage = isChapterFirstPage
    }

    var body: some View {
        Group {
            if ignoresSafeArea {
                overlayContent.ignoresSafeArea()
            } else {
                overlayContent
            }
        }
        .allowsHitTesting(false)
    }

    private var overlayContent: some View {
        GeometryReader { geometry in
            let layout = viewportLayout ?? ReaderViewportLayout(
                bounds: CGRect(origin: .zero, size: geometry.size),
                safeAreaInsets: safeAreaInsets,
                horizontalPadding: 0,
                topMargin: 0,
                bottomMargin: 0,
                widgetInsets: widgetInsets,
                visibility: visibility,
                allowsDoubleColumn: false,
                fontSize: fontSize,
                isScroll: true
            )
            let bars = visibility.pageInfoBars
            ZStack(alignment: .topLeading) {
                if !bars.headerIsEmpty, layout.title.width > 0, layout.title.height > 0 {
                    moduleBar(kind: .header, rect: layout.title)
                        .offset(x: layout.title.minX, y: layout.title.minY)
                }
                if visibility.showsFooter, layout.footer.width > 0, layout.footer.height > 0 {
                    moduleBar(kind: .footer, rect: layout.footer)
                        .offset(x: layout.footer.minX, y: layout.footer.minY)
                }
            }
            .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
        }
    }

    private enum BarKind { case header, footer }

    /// 模块化页眉 / 页脚：与 UIKit 分页渲染共用 `ReaderPageBarLayoutSolver`。
    private func moduleBar(kind: BarKind, rect: CGRect) -> some View {
        let bars = visibility.pageInfoBars
        let isHeader = kind == .header
        let styleSize: CGFloat = isHeader ? visibility.headerStyle.fontSize : visibility.footerStyle.fontSize
        let styleWeight: Double = isHeader ? visibility.headerStyle.fontWeight : visibility.footerStyle.fontWeight
        let resolved = ReaderPageBarLayoutSolver.resolve(
            leading: isHeader ? bars.headerLeading : bars.footerLeading,
            trailing: isHeader ? bars.headerTrailing : bars.footerTrailing,
            isChapterFirstPage: isChapterFirstPage,
            bookTitle: bookTitle,
            chapterTitle: chapterTitle,
            chapterPageText: chapterPageText,
            chapterProgressText: chapterProgressText,
            bookProgressText: bookProgressText,
            bookPageText: bookPageText,
            snapshot: snapshot
        )
        let result = ReaderPageBarLayoutSolver.layout(
            leading: resolved.leading,
            trailing: resolved.trailing,
            availableWidth: rect.width,
            styleFontSize: CGFloat(styleSize),
            styleFontWeight: styleWeight
        )
        // 栏矩形按真实栏高预留（含上下内边距）；内容按求解行高在栏内垂直居中。
        let verticalInset = max(0, (rect.height - result.rowHeight) / 2)
        return ZStack(alignment: .topLeading) {
            ForEach(Array((result.leading + result.trailing).enumerated()), id: \.offset) { _, placed in
                placedView(placed, font: result.font, isHeader: isHeader)
                    .offset(x: placed.frame.minX, y: verticalInset + placed.frame.minY)
            }
        }
        .frame(width: rect.width, height: rect.height, alignment: .topLeading)
        .clipped()
    }

    @ViewBuilder
    private func placedView(_ placed: ReaderPageBarLayoutSolver.Placed, font: UIFont, isHeader: Bool) -> some View {
        if placed.kind == .batteryIcon {
            if let level = snapshot.batteryLevel {
                WKJBatteryView(
                    level: Double(max(0, min(1, level))),
                    tintColor: textColor,
                    scale: max(0.6, placed.frame.width / ReaderPageFooterStyle.baselineBatterySize.width)
                )
                .frame(width: placed.frame.width, height: placed.frame.height)
            }
        } else if let text = placed.text {
            let base = Text(text)
                .font(Font(font))
                .foregroundStyle(placed.kind == nil ? textColor.opacity(0.55) : textColor)
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: placed.frame.width, height: placed.frame.height, alignment: .leading)
            if showsAccessibilityIdentifiers, isHeader, placed.kind == .chapterTitle {
                base.accessibilityIdentifier("reader.page.title")
            } else if showsAccessibilityIdentifiers, !isHeader,
                      placed.kind == .chapterPage || placed.kind == .bookProgress {
                base.accessibilityIdentifier("reader.progress")
            } else {
                base
            }
        }
    }

}
