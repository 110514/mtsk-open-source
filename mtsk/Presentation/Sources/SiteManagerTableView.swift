//
//  SiteManagerTableView.swift
//  mtsk
//
//  1:1 Replica of Xiangse (Tg@TrollstoreKios) ConfigSourceModelListCon UITableView.
//

import UIKit
import SwiftUI

/// 列表尺寸：双行书源行统一为 56pt（独立于书架的 `AppRowSwipeActions.rowHeight`）。
enum SiteManagerTableMetrics {
    static let rowHeight: CGFloat = 56
    static let inkHeaderHeight: CGFloat = 30
}

struct SiteManagerTableView: UIViewRepresentable {
    let sections: [SiteManagerSectionModel]
    let isEditingList: Bool
    /// 手动排序态：UIKit editing + 拖动手柄，只许分区内拖动。
    var isSortingList: Bool = false
    let selectedSourceIDs: Set<String>
    let pinnedTopIDs: Set<String>
    /// 本页新导入的书源（退出页面即清除）、右侧悬浮索引栏可见时给行尾留出空间、索引栏点按后的滚动请求。
    var newlyImportedAliases: Set<String> = []
    /// 每行第二行展示的结构化元数据（状态圆点 + `格式 · 分组 · 耗时` / `仅发现` / `搜索屡次失败`）。
    var rowMeta: [String: SiteManagerRowMeta] = [:]
    var reservesIndexSpace: Bool = false
    var scrollRequest: SiteManagerTableScrollRequest? = nil
    let bottomPadding: CGFloat

    let onTap: (SourceSummary) -> Void
    var onToggleEnabled: ((SourceSummary) -> Void)? = nil
    /// 长按上下文菜单「选择」：进入编辑态并选中该书源（替代旧的长按直进编辑）。
    let onEdit: (SourceSummary) -> Void
    /// 长按上下文菜单「检测此源」。
    let onCheck: (SourceSummary) -> Void
    /// 长按上下文菜单「设置分组」。
    let onSetGroups: (SourceSummary) -> Void
    let onToggleTop: (SourceSummary) -> Void
    let onShare: (SourceSummary) -> Void
    let onDelete: (SourceSummary) -> Void
    let onToggleSelection: (SourceSummary) -> Void
    /// 拖动落手：回调拖动后的全部分区 id 表（顺序与 sections 对齐）。
    var onMove: (([[String]]) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeUIView(context: Context) -> UITableView {
        let tableView = UITableView(frame: .zero, style: .plain)
        context.coordinator.applySkin(to: tableView)
        context.coordinator.appliedSkinID = Self.currentSkinID
        tableView.separatorStyle = .singleLine
        tableView.separatorInset = UIEdgeInsets(top: 0, left: 16, bottom: 0, right: 0)
        tableView.sectionFooterHeight = 0
        tableView.estimatedSectionFooterHeight = 0
        tableView.showsVerticalScrollIndicator = true
        tableView.keyboardDismissMode = .onDrag

        tableView.register(SiteSourceCell.self, forCellReuseIdentifier: SiteSourceCell.reuseID)
        tableView.register(SiteSectionHeaderView.self, forHeaderFooterViewReuseIdentifier: SiteSectionHeaderView.reuseID)

        tableView.dataSource = context.coordinator
        tableView.delegate = context.coordinator

        return tableView
    }

    /// 主题标识：id + base 决定表格取色（纸墨 / 系统）。主题切换时用它触发 UIKit 局部重取色。
    fileprivate static var currentSkinID: String {
        let theme = AppTheme.current
        return "\(theme.id)#\(theme.base.rawValue)"
    }

    func updateUIView(_ tableView: UITableView, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self
        if tableView.isEditing != isSortingList {
            tableView.setEditing(isSortingList, animated: true)
        }
        // 拖动进行中整表刷新会打断拖拽：先不应用新快照，落手后
        // moveRowAt 回调触发的下一次更新再同步。
        if tableView.hasActiveDrag {
            return
        }
        // iOS 16 不再靠 .id 重建整树，UIKit 表格需在此检测主题变化后局部重取色。
        let skinID = Self.currentSkinID
        if coordinator.appliedSkinID != skinID {
            coordinator.appliedSkinID = skinID
            coordinator.applySkin(to: tableView)
            coordinator.renderSnapshot = nil
        }
        if tableView.contentInset.bottom != bottomPadding {
            tableView.contentInset.bottom = bottomPadding
            tableView.verticalScrollIndicatorInsets.bottom = bottomPadding
        }
        let snapshot = RenderSnapshot(self)
        if coordinator.renderSnapshot != snapshot {
            let snapshotIDs = snapshot.sections.map { $0.rows.map(\.id) }
            // 落手后 VM 乐观重排回写的新序与表格本地序相同：只同步快照，
            // 不 reloadData，避免闪烁与滚动位置丢失。
            if coordinator.localSectionIDs == snapshotIDs {
                coordinator.renderSnapshot = snapshot
                coordinator.refreshVisibleCells(in: tableView)
            } else {
            coordinator.localSectionIDs = nil
            let structureChanged = coordinator.renderSnapshot?.sections.map { $0.rows.map(\.id) } != snapshotIDs
                || coordinator.renderSnapshot?.sections.map(\.title) != snapshot.sections.map(\.title)
            coordinator.renderSnapshot = snapshot
            // 关闭隐式动画：长按菜单收起、进入编辑态时整表 reloadData 配 SwiftUI 过渡动画会让其他行整行闪没再出现；
            // 结构没变时只原地刷新可见 cell，不重建整表。
            UIView.performWithoutAnimation {
                if structureChanged {
                    tableView.reloadData()
                    tableView.layoutIfNeeded()
                } else {
                    coordinator.refreshVisibleCells(in: tableView)
                }
            }
            }
        }
        if let request = scrollRequest, coordinator.lastScrollRequestID != request.id {
            coordinator.lastScrollRequestID = request.id
            coordinator.scroll(to: request.section, in: tableView)
        }
    }

    /// Compare only what the table displays; source scripts and JSON can be
    /// large and changes to other page state do not require reloading cells.
    fileprivate struct RenderSnapshot: Equatable {
        struct Row: Equatable {
            let id: String
            let title: String
            let enabled: Bool
            let isNew: Bool
            let meta: SiteManagerRowMeta?
        }
        struct Section: Equatable {
            let title: String
            let rows: [Row]
        }
        let sections: [Section]
        let editing: Bool
        let sorting: Bool
        let selected: Set<String>
        let reservesIndexSpace: Bool

        init(_ view: SiteManagerTableView) {
            sections = view.sections.map { section in
                Section(title: section.title, rows: section.sources.map { source in
                    Row(
                        id: source.id,
                        title: source.name.trimmingCharacters(in: .whitespacesAndNewlines),
                        enabled: source.isEnabled,
                        isNew: view.newlyImportedAliases.contains(source.id),
                        meta: view.rowMeta[source.alias]
                    )
                })
            }
            editing = view.isEditingList
            sorting = view.isSortingList
            selected = view.selectedSourceIDs
            reservesIndexSpace = view.reservesIndexSpace
        }
    }

    final class Coordinator: NSObject, UITableViewDataSource, UITableViewDelegate {
        var parent: SiteManagerTableView
        /// 拖动落手后的本地分区序：VM 回写同序时据此跳过 reloadData；
        /// 外部数据变化（新快照序不同）时清掉，以数据为准。
        fileprivate var localSectionIDs: [[String]]?
        fileprivate var renderSnapshot: RenderSnapshot?
        fileprivate var appliedSkinID: String?
        fileprivate var lastScrollRequestID: UUID?

        init(_ parent: SiteManagerTableView) {
            self.parent = parent
            super.init()
        }

        /// 按当前主题重取表格色与尺寸。主题切换（iOS 16 不整树重建）时调用。
        fileprivate func applySkin(to tableView: UITableView) {
            let ink = AppSkinLayout.active.siteManager.isInk
            tableView.backgroundColor = ink ? InkPaper.uiCanvas : .systemGroupedBackground
            tableView.separatorColor = ink ? InkPaper.uiHairline : nil
            tableView.rowHeight = SiteManagerTableMetrics.rowHeight
            tableView.estimatedRowHeight = tableView.rowHeight
            tableView.sectionHeaderHeight = ink ? SiteManagerTableMetrics.inkHeaderHeight : 28
            tableView.estimatedSectionHeaderHeight = tableView.sectionHeaderHeight
        }

        /// 不复用整表 reloadData，原地刷新可见行（编辑态切换、勾选变化、行内容变化）。
        fileprivate func refreshVisibleCells(in tableView: UITableView) {
            for indexPath in tableView.indexPathsForVisibleRows ?? []
            where indexPath.section < parent.sections.count && indexPath.row < parent.sections[indexPath.section].sources.count {
                if let cell = tableView.cellForRow(at: indexPath) as? SiteSourceCell { configure(cell, at: indexPath) }
            }
        }

        private func configure(_ cell: SiteSourceCell, at indexPath: IndexPath) {
            let source = parent.sections[indexPath.section].sources[indexPath.row]
            cell.onToggleChanged = { [weak self] _ in self?.toggleEnabled(sourceID: source.id) }
            cell.configure(
                with: source,
                isEditing: parent.isEditingList,
                isSelected: parent.selectedSourceIDs.contains(source.id),
                isNew: parent.newlyImportedAliases.contains(source.id),
                rowMeta: parent.rowMeta[source.alias],
                reservesIndexSpace: parent.reservesIndexSpace,
                showsToggle: !parent.isEditingList && !parent.isSortingList && parent.onToggleEnabled != nil
            )
        }

        private func toggleEnabled(sourceID: String) {
            if let source = parent.sections.lazy.flatMap(\.sources).first(where: { $0.id == sourceID }) {
                parent.onToggleEnabled?(source)
            }
        }

        fileprivate func scroll(to section: Int, in tableView: UITableView) {
            guard section >= 0, section < parent.sections.count else { return }
            guard !parent.sections[section].sources.isEmpty else {
                return tableView.setContentOffset(CGPoint(x: 0, y: -tableView.adjustedContentInset.top), animated: true)
            }
            let indexPath = IndexPath(row: 0, section: section)
            // 等当前点击事件处理完、表格状态稳定后再滚动。
            DispatchQueue.main.async { [weak tableView] in
                guard let tableView, indexPath.section < tableView.numberOfSections,
                      indexPath.row < tableView.numberOfRows(inSection: indexPath.section) else { return }
                tableView.scrollToRow(at: indexPath, at: .top, animated: true)
            }
        }

        // MARK: - UITableViewDataSource

        func numberOfSections(in tableView: UITableView) -> Int {
            parent.sections.count
        }

        func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
            guard section < parent.sections.count else { return 0 }
            return parent.sections[section].sources.count
        }

        func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
            guard let cell = tableView.dequeueReusableCell(
                withIdentifier: SiteSourceCell.reuseID,
                for: indexPath
            ) as? SiteSourceCell else {
                return UITableViewCell()
            }
            configure(cell, at: indexPath)
            return cell
        }

        // MARK: - Section Headers

        func tableView(_ tableView: UITableView, viewForHeaderInSection section: Int) -> UIView? {
            guard section < parent.sections.count else { return nil }
            // 分组固定是 5 个（TOP / 小说 / 漫画 / 音频 / 视频），索引栏按**位置**跳转，
            // 所以空分组不能从数组里删掉，只能不画表头——否则会出现一个底下没有任何行的
            // 孤立标题（实测：86 个源里没有音频和视频源，顶部和底部各留一截空标题）。
            guard !parent.sections[section].sources.isEmpty else { return nil }
            let title = parent.sections[section].title
            guard let header = tableView.dequeueReusableHeaderFooterView(
                withIdentifier: SiteSectionHeaderView.reuseID
            ) as? SiteSectionHeaderView else {
                return nil
            }
            header.configure(title: title)
            return header
        }

        func tableView(_ tableView: UITableView, heightForHeaderInSection section: Int) -> CGFloat {
            guard section < parent.sections.count,
                  !parent.sections[section].sources.isEmpty else {
                // 0 会被 UITableView 当成「用默认高度」，要用这个值才真的收掉。
                return .leastNormalMagnitude
            }
            return AppSkinLayout.active.siteManager.isInk ? SiteManagerTableMetrics.inkHeaderHeight : 28
        }

        // MARK: - UITableViewDelegate

        func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
            tableView.deselectRow(at: indexPath, animated: true)
            // 排序态点行不进详情、不勾选，只拖动。
            guard !parent.isSortingList else { return }
            guard indexPath.section < parent.sections.count,
                  indexPath.row < parent.sections[indexPath.section].sources.count else { return }
            let source = parent.sections[indexPath.section].sources[indexPath.row]

            if parent.isEditingList {
                parent.onToggleSelection(source)
            } else {
                parent.onTap(source)
            }
        }

        // MARK: - Manual Reorder

        func tableView(_ tableView: UITableView, canMoveRowAt indexPath: IndexPath) -> Bool {
            parent.isSortingList
        }

        func tableView(
            _ tableView: UITableView,
            editingStyleForRowAt indexPath: IndexPath
        ) -> UITableViewCell.EditingStyle {
            .none
        }

        func tableView(_ tableView: UITableView, shouldIndentWhileEditingRowAt indexPath: IndexPath) -> Bool {
            false
        }

        /// 跨区拖动意味着改置顶/改类型，不是排序：目标钳制回源分区。
        func tableView(
            _ tableView: UITableView,
            targetIndexPathForMoveFromRowAt sourceIndexPath: IndexPath,
            toProposedIndexPath proposedDestinationIndexPath: IndexPath
        ) -> IndexPath {
            guard proposedDestinationIndexPath.section != sourceIndexPath.section else {
                return proposedDestinationIndexPath
            }
            let lastRow = max(tableView.numberOfRows(inSection: sourceIndexPath.section) - 1, 0)
            let row = proposedDestinationIndexPath.section < sourceIndexPath.section ? 0 : lastRow
            return IndexPath(row: row, section: sourceIndexPath.section)
        }

        func tableView(
            _ tableView: UITableView,
            moveRowAt sourceIndexPath: IndexPath,
            to destinationIndexPath: IndexPath
        ) {
            let base = localSectionIDs ?? parent.sections.map { $0.sources.map(\.id) }
            let moved = SourceManualOrderPolicy.movedSectionIDs(
                base,
                fromSection: sourceIndexPath.section, fromRow: sourceIndexPath.row,
                toSection: destinationIndexPath.section, toRow: destinationIndexPath.row
            )
            localSectionIDs = moved
            guard moved != base else { return }
            parent.onMove?(moved)
        }

        // MARK: - Trailing Swipe Actions

        func tableView(
            _ tableView: UITableView,
            trailingSwipeActionsConfigurationForRowAt indexPath: IndexPath
        ) -> UISwipeActionsConfiguration? {
            if parent.isEditingList || parent.isSortingList { return nil }
            guard indexPath.section < parent.sections.count,
                  indexPath.row < parent.sections[indexPath.section].sources.count else { return nil }
            let source = parent.sections[indexPath.section].sources[indexPath.row]
            let isTop = parent.pinnedTopIDs.contains(source.id)

            return AppRowSwipeActions.configuration(
                isPinned: isTop,
                middleTitle: String(localized: "分享"),
                middleSystemImage: "square.and.arrow.up",
                onDelete: { [weak self] in self?.parent.onDelete(source) },
                onMiddle: { [weak self] in self?.parent.onShare(source) },
                onPin: { [weak self] in self?.parent.onToggleTop(source) }
            )
        }

        // MARK: - Context Menu

        /// 长按弹系统上下文菜单，替代旧的长按直进编辑态。
        /// 顺序：选择（批量编辑主入口）→ 检测此源 → 设置分组；删除用 displayInline 分隔线圈出、置底。
        /// 置顶与分享和左滑菜单重复，只在左滑保留。
        func tableView(
            _ tableView: UITableView,
            contextMenuConfigurationForRowAt indexPath: IndexPath,
            point: CGPoint
        ) -> UIContextMenuConfiguration? {
            guard !parent.isEditingList, !parent.isSortingList,
                  indexPath.section < parent.sections.count,
                  indexPath.row < parent.sections[indexPath.section].sources.count else { return nil }
            let source = parent.sections[indexPath.section].sources[indexPath.row]
            return UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
                guard let self else { return UIMenu() }
                let select = UIAction(
                    title: String(localized: "选择"),
                    image: UIImage(systemName: "checkmark")
                ) { _ in self.parent.onEdit(source) }
                let check = UIAction(
                    title: String(localized: "检测此源"),
                    image: UIImage(systemName: "checkmark.shield")
                ) { _ in self.parent.onCheck(source) }
                let setGroups = UIAction(
                    title: String(localized: "设置分组"),
                    image: UIImage(systemName: "tag")
                ) { _ in self.parent.onSetGroups(source) }
                let delete = UIAction(
                    title: String(localized: "删除"),
                    image: UIImage(systemName: "trash"),
                    attributes: .destructive
                ) { _ in self.parent.onDelete(source) }
                return UIMenu(children: [
                    UIMenu(options: .displayInline, children: [select, check, setGroups]),
                    UIMenu(options: .displayInline, children: [delete])
                ])
            }
        }
    }
}

// MARK: - Floating Section Index Bar

/// 右侧悬浮索引栏：独立叠在列表之上（不再用 UITableView 原生索引），分节表头底色垫片不会挡住索引小字。
struct SiteManagerIndexBar: View {
    struct Entry: Identifiable {
        let section: Int; let letter: String
        var id: Int { section }
    }
    let entries: [Entry]
    let onSelect: (Int) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(entries) { entry in
                Button {
                    AppHaptics.selection()
                    onSelect(entry.section)
                } label: {
                    Text(entry.letter)
                        .font(.system(size: 10.5, weight: .bold))
                        .foregroundStyle(AppSkinLayout.active.siteManager.isInk ? InkPaper.accent : XiangseStyle.readerAccent)
                        .frame(minWidth: 26, minHeight: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("跳到\(SiteManagerSectionIndex.title(for: entry.section))")
                .accessibilityIdentifier("site.index.section.\(entry.section)")
            }
        }
        .padding(.vertical, 4)
    }
}

// MARK: - SiteSourceCell

private final class SiteSourceCell: UITableViewCell {
    static let reuseID = "SiteSourceCell"

    private let checkmarkImageView: UIImageView = {
        let iv = UIImageView()
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.contentMode = .scaleAspectFit
        iv.tintColor = UIColor(AppPalette.selectionAccent)
        return iv
    }()

    private let titleLabelView: UILabel = {
        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = UIFont.systemFont(ofSize: 15.5)
        label.lineBreakMode = .byTruncatingTail
        label.numberOfLines = 1
        return label
    }()

    private let statusDotView: UIView = {
        let view = UIView()
        view.translatesAutoresizingMaskIntoConstraints = false
        view.layer.cornerRadius = 3
        view.layer.masksToBounds = true
        view.isHidden = true
        view.setContentHuggingPriority(.required, for: .horizontal)
        view.setContentCompressionResistancePriority(.required, for: .horizontal)
        NSLayoutConstraint.activate([
            view.widthAnchor.constraint(equalToConstant: 6),
            view.heightAnchor.constraint(equalToConstant: 6)
        ])
        return view
    }()

    private let subtitleLabelView: UILabel = {
        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = UIFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        label.lineBreakMode = .byTruncatingTail
        label.numberOfLines = 1
        return label
    }()

    private let subtitleStack: UIStackView = {
        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 5
        return stack
    }()

    private let textStack: UIStackView = {
        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .vertical
        stack.alignment = .leading
        stack.spacing = 3
        return stack
    }()

    /// 新导入书源的绿色「新增」标签（仅本页新导入当次出现）。
    private let newBadge: SiteFormatBadgeLabel = {
        let label = SiteFormatBadgeLabel.make(text: "新增", weight: .semibold)
        label.isHidden = true
        return label
    }()

    /// 行尾仅承载开关（以及本页新导入时的绿色「新增」标签），书源格式已移至第二行，保持右侧干净对齐。
    private let trailingStack: UIStackView = {
        let stack = UIStackView()
        stack.translatesAutoresizingMaskIntoConstraints = false
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 8
        return stack
    }()

    private let toggleSwitch: UISwitch = {
        let toggle = UISwitch()
        toggle.setContentCompressionResistancePriority(.required, for: .horizontal)
        toggle.setContentHuggingPriority(.required, for: .horizontal)
        return toggle
    }()
    /// 开关值变化回调（由 Coordinator 绑定为按书源 id 查当前值再切换）。
    var onToggleChanged: ((Bool) -> Void)?

    private var checkmarkWidthConstraint: NSLayoutConstraint?
    private var checkmarkTrailingConstraint: NSLayoutConstraint?
    private var trailingConstraint: NSLayoutConstraint?

    override init(style: UITableViewCell.CellStyle, reuseIdentifier: String?) {
        super.init(style: style, reuseIdentifier: reuseIdentifier)
        selectionStyle = .none
        backgroundColor = AppSkinPalette.active.ui(.pageCanvas)
        contentView.backgroundColor = backgroundColor

        subtitleStack.addArrangedSubview(statusDotView)
        subtitleStack.addArrangedSubview(subtitleLabelView)
        textStack.addArrangedSubview(titleLabelView)
        textStack.addArrangedSubview(subtitleStack)

        trailingStack.addArrangedSubview(newBadge)
        trailingStack.addArrangedSubview(toggleSwitch)

        contentView.addSubview(checkmarkImageView)
        contentView.addSubview(textStack)
        contentView.addSubview(trailingStack)
        textStack.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabelView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        subtitleLabelView.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        toggleSwitch.addTarget(self, action: #selector(toggleValueChanged), for: .valueChanged)

        let widthC = checkmarkImageView.widthAnchor.constraint(equalToConstant: 0)
        let trailingC = textStack.leadingAnchor.constraint(equalTo: checkmarkImageView.trailingAnchor, constant: 0)
        let trailingEdgeC = trailingStack.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16)
        checkmarkWidthConstraint = widthC
        checkmarkTrailingConstraint = trailingC
        trailingConstraint = trailingEdgeC

        NSLayoutConstraint.activate([
            checkmarkImageView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            checkmarkImageView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            checkmarkImageView.heightAnchor.constraint(equalToConstant: 22),
            widthC,
            trailingC,
            textStack.trailingAnchor.constraint(lessThanOrEqualTo: trailingStack.leadingAnchor, constant: -12),
            textStack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            trailingStack.centerYAnchor.constraint(equalTo: contentView.centerYAnchor),
            trailingEdgeC
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    @objc private func toggleValueChanged(_ sender: UISwitch) {
        onToggleChanged?(sender.isOn)
    }

    func configure(
        with source: SourceSummary,
        isEditing: Bool,
        isSelected: Bool,
        isNew: Bool = false,
        rowMeta: SiteManagerRowMeta? = nil,
        reservesIndexSpace: Bool = false,
        showsToggle: Bool = false
    ) {
        let ink = AppSkinLayout.active.siteManager.isInk
        backgroundColor = ink ? InkPaper.uiCanvas : .systemBackground
        contentView.backgroundColor = backgroundColor

        let primaryColor = ink
            ? (source.isEnabled ? InkPaper.uiInk : InkPaper.uiInkTertiary)
            : (source.isEnabled ? .label : .secondaryLabel)
        let secondaryColor = ink ? InkPaper.uiInkSecondary : UIColor.secondaryLabel
        let dangerColor = AppSkinPalette.active.ui(.inkDanger)

        titleLabelView.font = ink ? .systemFont(ofSize: 15.5) : .systemFont(ofSize: 15)
        titleLabelView.textColor = primaryColor
        titleLabelView.text = source.name.trimmingCharacters(in: .whitespacesAndNewlines)

        if let rowMeta, !rowMeta.text.isEmpty {
            subtitleStack.isHidden = false
            subtitleLabelView.font = UIFont.monospacedDigitSystemFont(
                ofSize: 12,
                weight: rowMeta.isEmphasizedFailing ? .medium : .regular
            )
            let baseSubColor = rowMeta.isEmphasizedFailing ? dangerColor : secondaryColor
            subtitleLabelView.textColor = baseSubColor.withAlphaComponent(source.isEnabled ? 1 : 0.65)
            subtitleLabelView.text = rowMeta.text

            switch rowMeta.statusTone {
            case .none:
                statusDotView.isHidden = true
            case .healthy:
                statusDotView.isHidden = false
                statusDotView.backgroundColor = UIColor.systemGreen.withAlphaComponent(source.isEnabled ? 0.9 : 0.45)
            case .caution:
                statusDotView.isHidden = false
                statusDotView.backgroundColor = UIColor.systemOrange.withAlphaComponent(source.isEnabled ? 0.9 : 0.45)
            case .failing:
                statusDotView.isHidden = false
                statusDotView.backgroundColor = dangerColor.withAlphaComponent(source.isEnabled ? 1 : 0.5)
            }
        } else {
            subtitleStack.isHidden = true
            statusDotView.isHidden = true
            subtitleLabelView.text = nil
        }

        configureNewBadge(isNew: isNew, enabled: source.isEnabled)

        // 行尾留白：索引栏可见时多留一段，避免索引小字压住开关。
        trailingConstraint?.constant = reservesIndexSpace ? -36 : -16
        let showToggle = showsToggle && !isEditing
        toggleSwitch.isHidden = !showToggle
        toggleSwitch.isOn = source.isEnabled
        toggleSwitch.accessibilityLabel = "启用\(source.name)"

        if isEditing {
            checkmarkWidthConstraint?.constant = 22
            checkmarkTrailingConstraint?.constant = 12
            checkmarkImageView.isHidden = false
            let config = UIImage.SymbolConfiguration(pointSize: 18, weight: .regular)
            if isSelected {
                checkmarkImageView.image = UIImage(systemName: "checkmark.circle.fill", withConfiguration: config)
                checkmarkImageView.tintColor = UIColor(AppPalette.selectionAccent)
            } else {
                checkmarkImageView.image = UIImage(systemName: "circle", withConfiguration: config)
                checkmarkImageView.tintColor = ink ? InkPaper.uiInkTertiary : .systemGray3
            }
        } else {
            checkmarkWidthConstraint?.constant = 0
            checkmarkTrailingConstraint?.constant = 0
            checkmarkImageView.isHidden = true
            checkmarkImageView.image = nil
        }

        contentView.layoutIfNeeded()
    }
}

extension SiteSourceCell {
    /// 新导入提示：绿色文字 + 淡绿底。
    fileprivate func configureNewBadge(isNew: Bool, enabled: Bool) {
        newBadge.isHidden = !isNew
        guard isNew else { return }
        newBadge.textColor = UIColor { $0.userInterfaceStyle == .dark
            ? UIColor(red: 0.42, green: 0.84, blue: 0.55, alpha: 1) : UIColor(red: 0.13, green: 0.47, blue: 0.27, alpha: 1)
        }.withAlphaComponent(enabled ? 1 : 0.5)
        newBadge.backgroundColor = UIColor.systemGreen.withAlphaComponent(enabled ? 0.16 : 0.08)
        newBadge.accessibilityLabel = "新导入书源"
    }
}

/// 带内边距的小标签。
private final class SiteFormatBadgeLabel: UILabel {
    private let insets = UIEdgeInsets(top: 2, left: 5, bottom: 2, right: 5)

    /// 格式标签与「新增」标签共用的样式：固定字号、圆角、抗压缩。
    static func make(text: String, weight: UIFont.Weight) -> SiteFormatBadgeLabel {
        let label = SiteFormatBadgeLabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        label.font = UIFont.systemFont(ofSize: 10.5, weight: weight)
        label.textAlignment = .center
        label.layer.cornerRadius = 4
        label.layer.masksToBounds = true
        label.text = text
        label.setContentCompressionResistancePriority(.required, for: .horizontal)
        label.setContentHuggingPriority(.required, for: .horizontal)
        return label
    }

    override var intrinsicContentSize: CGSize {
        let size = super.intrinsicContentSize
        return CGSize(width: size.width + insets.left + insets.right, height: size.height + insets.top + insets.bottom)
    }

    override func drawText(in rect: CGRect) {
        super.drawText(in: rect.inset(by: insets))
    }
}

// MARK: - SiteSectionHeaderView

private final class SiteSectionHeaderView: UITableViewHeaderFooterView {
    static let reuseID = "SiteSectionHeaderView"

    private let titleLabelView: UILabel = {
        let label = UILabel()
        label.translatesAutoresizingMaskIntoConstraints = false
        return label
    }()

    /// 吸顶时 UITableView 会把表头宽度缩掉右侧索引条的位置，底色就在索引条下面断出一条白缝。
    /// 底色改由这个加宽的垫片画，往右多伸一段并关掉裁剪，吸顶和随滚两种状态下band 都是整宽的；
    /// 右侧索引小字由独立的悬浮索引栏（`SiteManagerIndexBar`）画在表格上层，不会被垫片挡住。
    private let bandView: UIView = {
        let view = UIView()
        view.translatesAutoresizingMaskIntoConstraints = false
        return view
    }()

    override init(reuseIdentifier: String?) {
        super.init(reuseIdentifier: reuseIdentifier)
        contentView.backgroundColor = .clear
        bandView.backgroundColor = AppSkinPalette.active.ui(.groupedCanvas)
        clipsToBounds = false
        contentView.clipsToBounds = false

        contentView.addSubview(bandView)
        contentView.addSubview(titleLabelView)
        NSLayoutConstraint.activate([
            bandView.topAnchor.constraint(equalTo: contentView.topAnchor),
            bandView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
            bandView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            bandView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: 44),

            titleLabelView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor, constant: 16),
            titleLabelView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor, constant: -16),
            titleLabelView.centerYAnchor.constraint(equalTo: contentView.centerYAnchor)
        ])
        configureTextStyle()
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String) {
        configureTextStyle()
        titleLabelView.text = title
    }

    private func configureTextStyle() {
        let ink = AppSkinLayout.active.siteManager.isInk
        titleLabelView.font = UIFont.systemFont(ofSize: 13, weight: ink ? .semibold : .regular)
        titleLabelView.textColor = ink ? InkPaper.uiInkSecondary : .secondaryLabel
        bandView.backgroundColor = AppSkinPalette.active.ui(.groupedCanvas)
    }
}
