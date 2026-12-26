import SwiftUI

// 书籍详情页操作区的只读展示模型与各主题独立外观组件（Label / Layout）。
// 所有 Button、NavigationLink、禁用条件、长按菜单与无障碍标识由 BookDetailView 的共享触发器维护。

struct DetailReadingActionState: Equatable {
    let title: String
    let canRead: Bool
    let isAudio: Bool
}

struct DetailBookshelfActionState: Equatable {
    let isInBookshelf: Bool
    let title: String
}

private extension View {
    /// 保留每套主题的按钮轮廓与最小高度，允许翻译或动态字体占用第二行。
    func detailActionTitle() -> some View {
        lineLimit(2)
            .multilineTextAlignment(.center)
            .minimumScaleFactor(0.9)
            .fixedSize(horizontal: false, vertical: true)
    }
}

/// 仅排列已绑定的共享控件，隐藏条件与导航仍由详情页负责。
private struct DetailActionSlots<Reading: View, Bookshelf: View, Catalog: View>: View {
    let order: [ThemeDetailAction]
    let reading: Reading
    let bookshelf: Bookshelf
    let catalog: Catalog

    var body: some View {
        ForEach(order, id: \.rawValue) { action in
            switch action {
            case .startReading: reading
            case .toggleBookshelf: bookshelf
            case .catalog: catalog
            }
        }
    }
}

// MARK: - 经典（classic）

struct BookDetailClassicActionBar<Bookshelf: View, Reading: View>: View {
    private let order: [ThemeDetailAction]
    private let bookshelf: Bookshelf
    private let reading: Reading

    init(
        order: [ThemeDetailAction],
        @ViewBuilder bookshelf: () -> Bookshelf,
        @ViewBuilder reading: () -> Reading
    ) {
        self.order = order
        self.bookshelf = bookshelf()
        self.reading = reading()
    }

    var body: some View {
        AppGlassGroup(spacing: 12) {
            HStack(spacing: 12) {
                DetailActionSlots(order: order, reading: reading, bookshelf: bookshelf, catalog: EmptyView())
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
        .padding(.bottom, 6)
    }
}

struct BookDetailClassicBookshelfLabel: View {
    let state: DetailBookshelfActionState

    var body: some View {
        Text(state.title)
            .appFont(size: 16, weight: .medium)
            .foregroundStyle(Color.primary)
            .detailActionTitle()
            .frame(maxWidth: .infinity)
            .padding(.vertical, AppSpacing.small)
            .frame(minHeight: 48)
            .appGlass(in: Capsule(), fallback: Color(.secondarySystemFill), interactive: true)
            .contentShape(Capsule())
    }
}

struct BookDetailClassicReadingLabel: View {
    let state: DetailReadingActionState

    var body: some View {
        Text(state.title)
            .appFont(size: 16, weight: .semibold)
            .foregroundStyle(.white)
            .detailActionTitle()
            .frame(maxWidth: .infinity)
            .padding(.vertical, AppSpacing.small)
            .frame(minHeight: 48)
            .appGlass(
                in: Capsule(),
                tint: state.canRead ? XiangseStyle.readerAccent : nil,
                fallback: state.canRead ? XiangseStyle.readerAccent : Color(.systemGray4),
                interactive: true
            )
            .contentShape(Capsule())
    }
}

// MARK: - 纸墨（ink）

struct BookDetailInkActionRow<Reading: View, Bookshelf: View, Catalog: View>: View {
    private let order: [ThemeDetailAction]
    private let reading: Reading
    private let bookshelf: Bookshelf
    private let catalog: Catalog

    init(
        order: [ThemeDetailAction],
        @ViewBuilder reading: () -> Reading,
        @ViewBuilder bookshelf: () -> Bookshelf,
        @ViewBuilder catalog: () -> Catalog
    ) {
        self.order = order
        self.reading = reading()
        self.bookshelf = bookshelf()
        self.catalog = catalog()
    }

    var body: some View {
        HStack(spacing: 12) {
            DetailActionSlots(order: order, reading: reading, bookshelf: bookshelf, catalog: catalog)
        }
    }
}

struct BookDetailInkReadingLabel: View {
    let state: DetailReadingActionState
    let accent: Color

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: state.isAudio ? "headphones" : "book.pages")
                .font(.system(size: 17, weight: .semibold))
            Text(state.title)
                .appFont(size: 17, weight: .bold)
                .detailActionTitle()
        }
        .foregroundStyle(Color.white)
        .frame(maxWidth: .infinity)
        .padding(.vertical, AppSpacing.small)
        .frame(minHeight: 54)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(state.canRead ? accent : Color(.systemGray4))
        )
        .shadow(color: accent.opacity(state.canRead ? 0.28 : 0), radius: 12, x: 0, y: 6)
        .contentShape(Rectangle())
    }
}

struct BookDetailInkBookshelfLabel: View {
    let state: DetailBookshelfActionState
    let accent: Color

    var body: some View {
        Image(systemName: state.isInBookshelf ? "checkmark" : "plus")
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(state.isInBookshelf ? accent : InkPaper.ink)
            .frame(width: 54, height: 54)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(InkPaper.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(InkPaper.hairline, lineWidth: 0.6)
            )
            .contentShape(Rectangle())
    }
}

struct BookDetailInkCatalogLabel: View {
    var body: some View {
        Image(systemName: "list.bullet.indent")
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(InkPaper.ink)
            .frame(width: 54, height: 54)
            .background(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .fill(InkPaper.surface)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(InkPaper.hairline, lineWidth: 0.6)
            )
            .contentShape(Rectangle())
    }
}

// MARK: - 灯下（dengxia）

struct BookDetailDengxiaActionRow<Reading: View, Bookshelf: View>: View {
    private let order: [ThemeDetailAction]
    private let reading: Reading
    private let bookshelf: Bookshelf

    init(
        order: [ThemeDetailAction],
        @ViewBuilder reading: () -> Reading,
        @ViewBuilder bookshelf: () -> Bookshelf
    ) {
        self.order = order
        self.reading = reading()
        self.bookshelf = bookshelf()
    }

    var body: some View {
        HStack(spacing: 10) {
            DetailActionSlots(order: order, reading: reading, bookshelf: bookshelf, catalog: EmptyView())
        }
    }
}

struct BookDetailDengxiaReadingLabel: View {
    let state: DetailReadingActionState

    var body: some View {
        Text(state.title)
            .appFont(size: 16, weight: .medium)
            .foregroundStyle(.white)
            .detailActionTitle()
            .frame(maxWidth: .infinity)
            .padding(.vertical, AppSpacing.small)
            .frame(minHeight: 48)
            .background(Capsule().fill(state.canRead ? InkPaper.accent : Color(.systemGray3)))
            .contentShape(Capsule())
    }
}

struct BookDetailDengxiaBookshelfLabel: View {
    let state: DetailBookshelfActionState

    var body: some View {
        Text(state.title)
            .appFont(size: 15)
            .foregroundStyle(InkPaper.ink)
            .detailActionTitle()
            .padding(.horizontal, 20)
            .padding(.vertical, AppSpacing.small)
            .frame(minHeight: 48)
            .background(Capsule().fill(InkPaper.surface.opacity(0.8)))
            .contentShape(Capsule())
    }
}

// MARK: - 夜阑（yelan）

struct BookDetailYelanActionRow<Reading: View, Bookshelf: View, Catalog: View>: View {
    private let order: [ThemeDetailAction]
    private let reading: Reading
    private let bookshelf: Bookshelf
    private let catalog: Catalog

    init(
        order: [ThemeDetailAction],
        @ViewBuilder reading: () -> Reading,
        @ViewBuilder bookshelf: () -> Bookshelf,
        @ViewBuilder catalog: () -> Catalog
    ) {
        self.order = order
        self.reading = reading()
        self.bookshelf = bookshelf()
        self.catalog = catalog()
    }

    var body: some View {
        HStack(spacing: 10) {
            DetailActionSlots(order: order, reading: reading, bookshelf: bookshelf, catalog: catalog)
        }
    }
}

struct BookDetailYelanReadingLabel: View {
    let state: DetailReadingActionState

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: state.isAudio ? "headphones" : "book.pages")
                .font(.system(size: 17, weight: .semibold))
            Text(state.title)
                .appFont(size: 16, weight: .bold)
                .detailActionTitle()
        }
        .foregroundStyle(YelanStyle.buttonText)
        .frame(maxWidth: .infinity)
        .padding(.vertical, AppSpacing.small)
        .frame(minHeight: 52)
        .background(Capsule().fill(state.canRead ? YelanStyle.buttonFill : Color(.systemGray4)))
        .shadow(color: .black.opacity(0.3), radius: 12, x: 0, y: 6)
        .contentShape(Capsule())
    }
}

struct BookDetailYelanBookshelfLabel: View {
    let state: DetailBookshelfActionState

    var body: some View {
        Image(systemName: state.isInBookshelf ? "checkmark" : "plus")
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(state.isInBookshelf ? YelanStyle.accent : InkPaper.ink)
            .frame(width: 52, height: 52)
            .background(Circle().fill(InkPaper.surface))
            .overlay(Circle().strokeBorder(InkPaper.outline, lineWidth: 0.6))
            .contentShape(Circle())
    }
}

struct BookDetailYelanCatalogLabel: View {
    var body: some View {
        Image(systemName: "list.bullet.indent")
            .font(.system(size: 19, weight: .semibold))
            .foregroundStyle(InkPaper.ink)
            .frame(width: 52, height: 52)
            .background(Circle().fill(InkPaper.surface))
            .overlay(Circle().strokeBorder(InkPaper.outline, lineWidth: 0.6))
            .contentShape(Circle())
    }
}
