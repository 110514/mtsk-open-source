import SwiftUI
import UIKit

/// 每个书架只允许一行展开。外层 ScrollView 开始滚动时，结束当前行的系统编辑状态。
@MainActor
final class BookshelfSwipeSession: NSObject, ObservableObject, UIGestureRecognizerDelegate {
    private weak var activeTable: UITableView?
    private weak var outerPan: UIPanGestureRecognizer?
    private weak var dismissTap: UITapGestureRecognizer?

    func begin(_ table: UITableView) {
        guard table !== activeTable else { return }
        close(animated: true)
        activeTable = table
        BookshelfSwipeGate.isBlockingDrawer = true
        var ancestor = table.superview
        while let view = ancestor {
            if let scroll = view as? UIScrollView {
                outerPan = scroll.panGestureRecognizer
                outerPan?.addTarget(self, action: #selector(scrollBegan(_:)))
                let tap = UITapGestureRecognizer(target: self, action: #selector(handleDismissTap(_:)))
                tap.delegate = self
                tap.cancelsTouchesInView = true
                scroll.addGestureRecognizer(tap)
                dismissTap = tap
                break
            }
            ancestor = view.superview
        }
    }

    @objc private func handleDismissTap(_ gesture: UITapGestureRecognizer) {
        close(animated: true)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        Self.canDismissOnTap(touch.view)
    }

    /// 行表格里的点击继续交给各行和原生操作按钮；表格之外的空白区域才由会话直接收起。
    static func canDismissOnTap(_ view: UIView?) -> Bool {
        var current = view
        while let candidate = current {
            if candidate is UITableView { return false }
            current = candidate.superview
        }
        return true
    }

    @objc private func scrollBegan(_ gesture: UIPanGestureRecognizer) {
        guard gesture.state == .began,
              Self.shouldCloseForOuterPan(velocity: gesture.velocity(in: gesture.view)) else { return }
        close(animated: true)
    }

    /// 右滑收起操作时外层 pan 也可能刚进入 began；只允许纵向滚动主动结束编辑态，
    /// 横向收起交给 UIKit 原生动画，避免重复调用 setEditing(false) 打断整行。
    static func shouldCloseForOuterPan(velocity: CGPoint) -> Bool {
        abs(velocity.y) > abs(velocity.x)
    }

    func end(_ table: UITableView) {
        // 前一行的关闭动画可能在下一行展开后才结束。
        guard table === activeTable else { return }
        if let dismissTap {
            dismissTap.view?.removeGestureRecognizer(dismissTap)
            self.dismissTap = nil
        }
        outerPan?.removeTarget(self, action: #selector(scrollBegan(_:)))
        outerPan = nil
        activeTable = nil
        BookshelfSwipeGate.isBlockingDrawer = false
        BookshelfSwipeGate.noteHorizontalDragEnded()
    }

    func close(animated: Bool) {
        guard let table = activeTable else { return }
        end(table)
        table.setEditing(false, animated: animated)
    }

    func tap(_ action: () -> Void) {
        if activeTable != nil {
            close(animated: true)
            return
        }
        guard !BookshelfSwipeGate.isDrawerDragging, !BookshelfSwipeGate.shouldSuppressTap() else { return }
        action()
    }
}

/// 保持 LazyVGrid 的分列与懒加载。每个可见格子只承载一行，左滑完全由 UITableView 处理。
struct BookshelfSwipeRow<Content: View>: View {
    @EnvironmentObject private var container: DependencyContainer
    let session: BookshelfSwipeSession
    let rowHeight: CGFloat
    let isPinned: Bool
    let onPin: () -> Void
    let onDetail: () -> Void
    let onDelete: () -> Void
    let onTap: () -> Void
    let onTapCover: (() -> Void)?
    @ViewBuilder let content: ((_ coverAction: (() -> Void)?) -> Content)

    var body: some View {
        let book = content(onTapCover.map { action in { session.tap(action) } })
            .background(ShelfListAppearanceKind.active.hasTransparentBackground ? Color.clear : InkPaper.pageCanvas)
            .contentShape(Rectangle())
            .onTapGesture { session.tap(onTap) }
            // UIKit 托管的独立 SwiftUI 根不会自动继承书架环境。每次生成行内容时都传入同一个容器。
            .appContainerEnvironment(container)
        NativeShelfRow(session: session, rowHeight: rowHeight, isPinned: isPinned,
                       onPin: onPin, onDetail: onDetail, onDelete: onDelete, row: AnyView(book))
            .frame(maxWidth: .infinity)
            .frame(height: rowHeight)
    }
}

struct NativeShelfRow: UIViewControllerRepresentable {
    let session: BookshelfSwipeSession
    let rowHeight: CGFloat
    let isPinned: Bool
    let onPin: () -> Void
    let onDetail: () -> Void
    let onDelete: () -> Void
    let row: AnyView

    func makeUIViewController(context: Context) -> Controller { Controller(self) }

    func updateUIViewController(_ controller: Controller, context: Context) {
        controller.update(self)
    }

    static func dismantleUIViewController(_ controller: Controller, coordinator: ()) {
        controller.detach()
    }

    /// 表格只有一本书，上下留白也属于同一行，允许从封面顶部或底部起滑。
    private final class BookTable: UITableView {
        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            let target = super.hitTest(point, with: event)
            guard target != nil, contentInset.top > 0,
                  let cell = visibleCells.first as? BookCell else { return target }
            let cellPoint = cell.convert(point, from: self)
            guard !cell.bounds.contains(cellPoint) else { return target }
            // The hosting view extends above and below the compact UIKit cell.
            // Hit testing must cross the table boundary for that overflow to receive taps.
            return cell.hitTest(cellPoint, with: event) ?? target
        }

        override func indexPathForRow(at point: CGPoint) -> IndexPath? {
            guard bounds.contains(point), contentInset.top > 0 else {
                return super.indexPathForRow(at: point)
            }
            return super.indexPathForRow(at: CGPoint(x: point.x, y: bounds.midY))
        }
    }

    /// 保留 UIKit 管理的 contentView 尺寸。书籍上下超出胶囊行的部分也要响应封面点击和长按。
    private final class BookCell: UITableViewCell {
        weak var bookView: UIView?

        override func layoutSubviews() {
            super.layoutSubviews()
            // 进入或退出系统编辑状态时，重新确认上下溢出的书名和章节不被裁掉。
            guard bookView != nil else { return }
            if clipsToBounds { clipsToBounds = false }
            if contentView.clipsToBounds { contentView.clipsToBounds = false }
        }

        override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
            if let hit = super.hitTest(point, with: event) { return hit }
            guard !isHidden, alpha > 0.01, isUserInteractionEnabled,
                  !bounds.contains(point), let bookView else { return nil }
            return bookView.hitTest(bookView.convert(point, from: self), with: event)
        }
    }

    final class Controller: UIViewController, UITableViewDataSource, UITableViewDelegate {
        private var parentRow: NativeShelfRow
        private let table = BookTable(frame: .zero, style: .plain)
        private let cell = BookCell(style: .default, reuseIdentifier: nil)
        private var bookHost: UIHostingController<AnyView>?
        private var bookHeight: NSLayoutConstraint?

        init(_ row: NativeShelfRow) {
            parentRow = row
            super.init(nibName: nil, bundle: nil)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        override func loadView() {
            view = table
            table.backgroundColor = .clear
            table.separatorStyle = .none
            table.contentInsetAdjustmentBehavior = .never
            table.cellLayoutMarginsFollowReadableWidth = false
            table.insetsContentViewsToSafeArea = false
            table.estimatedRowHeight = 0
            table.scrollsToTop = false
            // 只禁用表格自身的滚动 pan，保留 UIKit 的行操作识别器。
            table.panGestureRecognizer.isEnabled = false
            table.delaysContentTouches = false
            table.dataSource = self
            table.delegate = self
            cell.backgroundColor = .clear
            cell.clipsToBounds = false
            cell.selectionStyle = .none
            cell.preservesSuperviewLayoutMargins = false
            cell.layoutMargins = .zero
            update(parentRow)
        }

        func update(_ row: NativeShelfRow) {
            parentRow = row
            guard isViewLoaded else { return }
            // iOS 26 的原生胶囊沿用书源行高，旧系统的矩形操作仍铺满整行。
            let height: CGFloat
            if #available(iOS 26.0, *) {
                height = min(row.rowHeight, AppRowSwipeActions.rowHeight)
            } else {
                height = row.rowHeight
            }
            let inset = (row.rowHeight - height) / 2
            if table.rowHeight != height || table.contentInset.top != inset {
                table.rowHeight = height
                table.contentInset = UIEdgeInsets(top: inset, left: 0, bottom: inset, right: 0)
                table.contentOffset = CGPoint(x: 0, y: -inset)
            }
            if #available(iOS 26.0, *) {
                updateBookHost(row)
            } else if #available(iOS 16.0, *) {
                cell.contentConfiguration = UIHostingConfiguration { row.row }.margins(.all, 0)
            } else {
                updateBookHost(row)
            }
        }

        private func updateBookHost(_ row: NativeShelfRow) {
            if let bookHost {
                bookHeight?.constant = row.rowHeight
                bookHost.rootView = row.row
                return
            }
            // 左滑时系统可能反复重排 contentView。只约束自己的视图，不改写系统的 frame，
            // 也不让 SwiftUI 在编辑状态变化时按胶囊的高度重新测量书籍。
            let host = UIHostingController(rootView: row.row)
            if #available(iOS 16.4, *) { host.safeAreaRegions = [] }
            addChild(host)
            let book = host.view!
            let content = cell.contentView
            content.clipsToBounds = false
            book.backgroundColor = .clear
            book.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(book)
            let height = book.heightAnchor.constraint(equalToConstant: row.rowHeight)
            NSLayoutConstraint.activate([
                book.leadingAnchor.constraint(equalTo: content.leadingAnchor),
                book.trailingAnchor.constraint(equalTo: content.trailingAnchor),
                book.centerYAnchor.constraint(equalTo: content.centerYAnchor),
                height
            ])
            cell.bookView = book
            host.didMove(toParent: self)
            bookHeight = height
            bookHost = host
        }

        func detach() {
            parentRow.session.end(table)
            table.delegate = nil
            table.dataSource = nil
        }

        override func viewDidDisappear(_ animated: Bool) {
            super.viewDidDisappear(animated)
            parentRow.session.end(table)
            table.setEditing(false, animated: false)
        }

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int { 1 }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell { cell }

        func tableView(_ tableView: UITableView, canEditRowAt indexPath: IndexPath) -> Bool {
            !BookshelfSwipeGate.isDrawerDragging
        }

        func tableView(_ tableView: UITableView, willBeginEditingRowAt indexPath: IndexPath) {
            parentRow.session.begin(tableView)
        }

        func tableView(_ tableView: UITableView, didEndEditingRowAt indexPath: IndexPath?) {
            parentRow.session.end(tableView)
        }

        func tableView(_ tableView: UITableView,
                       trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath) -> UISwipeActionsConfiguration? {
            guard !BookshelfSwipeGate.isDrawerDragging else { return nil }
            return AppRowSwipeActions.configuration(
                isPinned: parentRow.isPinned,
                middleTitle: String(localized: "详情"),
                middleSystemImage: "info.circle",
                onDelete: parentRow.onDelete,
                onMiddle: parentRow.onDetail,
                onPin: parentRow.onPin
            )
        }
    }
}

/// 书架行与负一屏抽屉手势的互斥门禁：
/// 1. 书籍行在横向拖动或已展开时，`isBlockingDrawer = true`，右滑收起行不会顺带拉出负一屏；
/// 2. 抽屉在拖动时，`isDrawerDragging = true`，书籍行不响应左滑或点击；
/// 3. 横向拖动刚结束的短暂窗口内抑制 `onTapGesture` 误触打开书籍。
@MainActor
enum BookshelfSwipeGate {
    static var isBlockingDrawer = false
    static var isDrawerDragging = false
    private static var lastHorizontalDragEndedAt: TimeInterval = 0

    static func noteHorizontalDragEnded() {
        lastHorizontalDragEndedAt = ProcessInfo.processInfo.systemUptime
    }

    static func shouldSuppressTap(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        now - lastHorizontalDragEndedAt < 0.15
    }
}
