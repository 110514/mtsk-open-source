//
//  ConfigTransferCatalog.swift
//  mtsk
//
//  「配置管理」的开关白名单。
//
//  设计原则：
//  1. 本功能**只处理各项功能开关与界面偏好**，绝不触碰书籍、书源、书架、
//     阅读进度、书签、RSS 订阅、登录凭据等内容数据。
//  2. 每一行都是"已登记"的键：导入时只有出现在本文件里的键才会被写入
//     UserDefaults，其它键一律拒绝——防止恶意或损坏的文件往 UserDefaults
//     里塞任意键值。
//  3. `ConfigTransferCatalogTests` 会扫描全工程 @AppStorage 用法，
//     要求新增开关要么登记在这里，要么显式写进排除清单，避免漏项。
//

import Foundation

// MARK: - 存储值类型

/// 开关在 UserDefaults 中的存储类型。
///
/// 覆盖"功能开关与界面偏好"实际用到的类型。
/// `data` 只承接 App 自己编码的小型设置对象（如听书快速开始配置、对话高亮默认样式），
/// 以 Base64 写入文件；Cookie、密钥、缓存等凭据/大对象不在白名单里，不可能被导出。
enum ConfigTransferValueKind: String, Codable, CaseIterable, Sendable {
    case bool
    case int
    case double
    case string
    /// 以 Base64 文本存放的 JSON/二进制偏好（如听书快速开始配置、对话高亮默认样式）。
    ///
    /// 仍然不会导出 Cookie、密钥这类"凭据型"二进制——这里只承接 App 自己编码的
    /// 小型设置对象，文件总大小另有 1 MB 上限。
    case data
}

// MARK: - 开关分组

/// 设置页里开关的归属，用于导入导出界面的分组展示与"按组勾选"。
enum ConfigTransferGroup: String, Codable, CaseIterable, Identifiable, Sendable {
    /// 书籍详情、章节列表等通用界面开关。
    case general
    /// 文本阅读器：字体、排版、翻页。
    case reader
    /// 阅读器状态栏、手势、点按区域、预加载。
    case readerInteraction
    /// 朗读与听书。
    case speech
    /// 书架：排序、更新策略、显示项。
    case bookshelf
    /// 搜索界面。
    case search
    /// 漫画阅读器。
    case comic
    /// 外观：皮肤、日夜间、阅读背景。
    case appearance
    /// 云备份与同步的开关（**不含**账号密码）。
    case backup
    /// 首页、发现页等其它界面开关。
    case interface

    var id: String { rawValue }

    var title: String {
        switch self {
        case .general: return String(localized: "通用")
        case .reader: return String(localized: "文本阅读")
        case .readerInteraction: return String(localized: "阅读手势与状态栏")
        case .speech: return String(localized: "朗读与听书")
        case .bookshelf: return String(localized: "书架")
        case .search: return String(localized: "搜索")
        case .comic: return String(localized: "漫画阅读")
        case .appearance: return String(localized: "外观")
        case .backup: return String(localized: "备份与同步")
        case .interface: return String(localized: "界面")
        }
    }

    /// 分组在界面上的展示顺序。
    static var displayOrder: [ConfigTransferGroup] {
        [.general, .reader, .readerInteraction, .speech, .bookshelf, .search, .comic, .appearance, .backup, .interface]
    }
}

// MARK: - 开关定义

/// 一个可导入导出的开关。
///
/// 注意这里**不能**声明 `Hashable` / `Equatable`：`validator` 是闭包，
/// 闭包无法合成相等性，声明了会直接编译失败（此前就犯过这个错）。
/// 界面只需要 `Identifiable`，用 `id` 做 diff 即可。
struct ConfigTransferSwitch: Identifiable, Sendable {
    /// UserDefaults 键名。
    let key: String
    /// 存储类型。
    let kind: ConfigTransferValueKind
    /// 界面上的中文名。
    let title: String
    /// 所属分组。
    let group: ConfigTransferGroup
    /// 可选的合法取值校验。返回 false 表示文件里的值无效，整包拒绝。
    ///
    /// 默认只做类型校验；对枚举型开关（月相、对齐、朗读引擎等）补上范围校验，
    /// 避免一个越界的整数把阅读器写进非法状态。
    let validator: (@Sendable (ConfigTransferValue) -> Bool)?

    /// 取值是否与**当前设备**绑定。
    ///
    /// 阅读背景选到导入的自定义主题时，`ReaderAppearanceLibrary` 会按本机主题库顺序
    /// 分配负数索引（首个是 `-1`）。这个索引只在本机有意义：别的设备可能没有这个主题，
    /// 或者同一个索引对应完全不同的图片。所以这类值不导出，导入时也只跳过这一项，
    /// 不因此拒绝整份文件（同一文件里的字号等设置照常恢复）。
    let isDeviceLocal: Bool

    var id: String { key }

    init(
        _ key: String,
        _ kind: ConfigTransferValueKind,
        _ title: String,
        _ group: ConfigTransferGroup,
        validator: (@Sendable (ConfigTransferValue) -> Bool)? = nil,
        isDeviceLocal: Bool = false
    ) {
        self.key = key
        self.kind = kind
        self.title = title
        self.group = group
        self.validator = validator
        self.isDeviceLocal = isDeviceLocal
    }
}

// MARK: - 开关取值

/// 一个开关的取值，按类型存一个标量。
enum ConfigTransferValue: Hashable, Sendable {
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case data(Data)

    var kind: ConfigTransferValueKind {
        switch self {
        case .bool: return .bool
        case .int: return .int
        case .double: return .double
        case .string: return .string
        case .data: return .data
        }
    }

    /// 界面展示用的文本。
    var displayText: String {
        switch self {
        case .bool(let value): return value ? String(localized: "开启") : String(localized: "关闭")
        case .int(let value): return String(value)
        case .double(let value): return String(format: "%.2f", value)
        case .string(let value): return value.isEmpty ? String(localized: "（空）") : value
        case .data(let value): return String(localized: "（\(value.count) 字节）")
        }
    }
}

// MARK: - 目录

/// 全部可导入导出的开关清单。
///
/// **新增功能开关时必须在这里登记**，否则它不会随配置一起迁移。
/// 单元的 `ConfigTransferCatalogTests` 会检测漏登记的 @AppStorage 键。
enum ConfigTransferCatalog {
    /// 有界枚举类开关的取值范围。
    private enum Bounds {
        /// 阅读主题索引（0…N），阅读器越界会回退默认，但仍做上限保护。
        ///
        /// 导入的自定义主题用负数索引，它们只在本机有意义：导出时已被剔除，
        /// 旧版本文件里若带着，`validate` 会把这一项计入忽略清单而不是拒绝整份文件
        /// （见 `ConfigTransferSwitch.isDeviceLocal`）。
        static let themeIndex = 0...64
        /// 繁体模式 / 字体转换。
        static let conversionMode = 0...4
        /// 文本对齐方式：`0` 左对齐、`1` 居中、`2` 右对齐、`3` 两端对齐（默认，与 `MTSKReaderTypesettingPipeline.textAlignment(from:)` 一致）。
        static let alignment = 0...3
        /// 排版样式。
        static let typesetStyle = 0...8
        /// 翻页模式：`0` 平移、`1` 仿真、`2` 上下、`3` 滚动、`4` 纸页、`5` 微光、`6` 水波纹（与 `MTSKReadPageContainer` 一致）。
        static let turnPage = 0...6
        /// 朗读引擎。
        static let speechEngine = 0...8
        /// 朗读语速。
        static let speechRate = 0.0...2.0
        /// 朗读音调。
        static let speechPitch = 0.25...4.0
        /// 字号。
        static let fontSize = 8.0...72.0
        /// 行距。
        static let lineSpacing = 0.0...48.0
        /// 段间距。
        static let paragraphSpacing = 0.0...96.0
        /// 首行缩进字数。
        static let headIndent = 0.0...8.0
        /// 状态栏字号。
        static let headerFontSize = 8.0...24.0
        /// 预加载章节数。
        static let prefetchCount = 0...20
        /// 自动同步间隔（小时）。
        static let syncIntervalHours = 1...168
    }

    /// 开关逐条登记。
    ///
    /// 与 `BackupConstants.settingKinds` 的区别：那里服务"整机备份"，包含
    /// RSS、WebDAV 账号等；这里**只列功能开关**，并额外补齐备份白名单遗漏的项。
    static let switches: [ConfigTransferSwitch] = generalSwitches
        + readerSwitches
        + readerInteractionSwitches
        + speechSwitches
        + bookshelfSwitches
        + searchSwitches
        + comicSwitches
        + appearanceSwitches
        + backupSwitches
        + interfaceSwitches

    static let switchesByKey: [String: ConfigTransferSwitch] = Dictionary(
        switches.map { ($0.key, $0) },
        uniquingKeysWith: { first, _ in first }
    )

    /// 按分组整理，供界面使用；组内顺序与 `switches` 声明顺序一致。
    static func switches(in group: ConfigTransferGroup) -> [ConfigTransferSwitch] {
        switches.filter { $0.group == group }
    }

    /// 构建期自检：键名重复即为配置错误，单测里会直接失败。
    static var duplicateKeys: [String] {
        var seen = Set<String>()
        var duplicates: [String] = []
        for item in switches where !seen.insert(item.key).inserted {
            duplicates.append(item.key)
        }
        return duplicates
    }

    /// 被登记在排除清单里的键数量，供单测做完整性核对。
    static var declaredSwitchCount: Int { switches.count }

    // MARK: 通用

    private static let generalSwitches: [ConfigTransferSwitch] = [
        ConfigTransferSwitch("bs_autoAddOnRead", .bool, "阅读后自动加入书架", .general),
        ConfigTransferSwitch("autoRead", .bool, "启动后继续上次阅读", .general),
        ConfigTransferSwitch("fanjianZi", .int, "繁体中文模式", .general,
                             validator: intIn(Bounds.conversionMode)),
        ConfigTransferSwitch("changLiang", .bool, "阅读时保持屏幕常亮", .general),
        ConfigTransferSwitch("app.haptics.enabled", .bool, "触感反馈", .general),
        ConfigTransferSwitch("bookshelf.openAnimation", .bool, "书籍打开动画", .general),
        ConfigTransferSwitch("sourceSwitch.relaxAuthorMatch", .bool, "换源时放宽作者匹配", .general),
        ConfigTransferSwitch("com.mtsk.readaloud.pill_compact", .bool, "朗读悬浮胶囊紧凑样式", .general)
    ]

    // MARK: 文本阅读

    private static let readerSwitches: [ConfigTransferSwitch] = [
        ConfigTransferSwitch("reader.theme.index", .int, "阅读背景", .reader,
                             validator: intIn(Bounds.themeIndex), isDeviceLocal: true),
        ConfigTransferSwitch("reader.appearance.mode", .string, "阅读明暗模式", .reader,
                             validator: stringIn(["system", "day", "night"])),
        ConfigTransferSwitch("reader.appearance.dayTheme", .int, "日间配色主题", .reader,
                             validator: intIn(Bounds.themeIndex), isDeviceLocal: true),
        ConfigTransferSwitch("reader.appearance.nightTheme", .int, "夜间配色主题", .reader,
                             validator: intIn(Bounds.themeIndex), isDeviceLocal: true),
        ConfigTransferSwitch("reader.wallpaper.index", .int, "阅读壁纸", .reader,
                             validator: intIn(Bounds.themeIndex), isDeviceLocal: true),
        ConfigTransferSwitch("tr_fontName", .string, "阅读字体", .reader),
        ConfigTransferSwitch("tr_fontSize", .double, "正文字号", .reader,
                             validator: doubleIn(Bounds.fontSize)),
        ConfigTransferSwitch("reader.line.spacing", .double, "行间距", .reader,
                             validator: doubleIn(Bounds.lineSpacing)),
        ConfigTransferSwitch("reader.typography.paragraphSpacing", .double, "段间距", .reader,
                             validator: doubleIn(Bounds.paragraphSpacing)),
        ConfigTransferSwitch("reader.typography.headIndentCharacters", .double, "首行缩进字数", .reader,
                             validator: doubleIn(Bounds.headIndent)),
        ConfigTransferSwitch("reader.alignment", .int, "文本对齐", .reader,
                             validator: intIn(Bounds.alignment)),
        ConfigTransferSwitch("reader.typeset.style", .int, "排版风格", .reader,
                             validator: intIn(Bounds.typesetStyle)),
        ConfigTransferSwitch("tr_turnPageType", .int, "翻页方式", .reader,
                             validator: intIn(Bounds.turnPage)),
        ConfigTransferSwitch("reader.page.turn.animation", .bool, "翻页动画", .reader),
        ConfigTransferSwitch(ReaderPreferencesStore.followsSystemReduceMotionKey, .bool, "跟随系统减弱动态效果", .reader),
        ConfigTransferSwitch("tr_iPadDoubleCol", .bool, "iPad 双栏显示", .reader),
        ConfigTransferSwitch("tr_autoDarkModel", .bool, "自动切换日夜间模式", .reader),
        ConfigTransferSwitch("tr_autoHomeIndicator", .bool, "自动隐藏 Home 指示条", .reader),
        ConfigTransferSwitch("tr_useLongPress", .bool, "长按选择文字", .reader),
        ConfigTransferSwitch("reader.tutorial.never.show", .bool, "不再显示阅读引导", .reader),
        ConfigTransferSwitch("reader.typography.titleWordSpacing", .double, "标题字距", .reader),
        ConfigTransferSwitch("reader.typography.titleLineSpacing", .double, "标题行距", .reader),
        ConfigTransferSwitch("reader.typography.titleParagraphSpacing", .double, "标题段距", .reader),
        ConfigTransferSwitch("reader.typography.titleFontWeight", .double, "标题字重", .reader),
        ConfigTransferSwitch("reader.typography.titleFontSizeOffset", .double, "标题字号偏移", .reader),
        ConfigTransferSwitch("reader.typography.wordSpacing", .double, "字间距", .reader),
        ConfigTransferSwitch("reader.layout.topMargin", .double, "上边距", .reader),
        ConfigTransferSwitch("reader.layout.bottomMargin", .double, "下边距", .reader),
        ConfigTransferSwitch("reader.layout.widgetLeft", .double, "状态栏左边距", .reader),
        ConfigTransferSwitch("reader.layout.widgetRight", .double, "状态栏右边距", .reader),
        ConfigTransferSwitch("reader.layout.widgetBottom", .double, "状态栏下边距", .reader),
        ConfigTransferSwitch("reader.layout.widgetTitleLeft", .double, "标题左边距", .reader),
        ConfigTransferSwitch("reader.layout.widgetTitleTop", .double, "标题上边距", .reader),
        ConfigTransferSwitch("reader.layout.marginsAreExtraSpace.v1", .bool, "边距为额外留白", .reader),
        ConfigTransferSwitch("reader.padding.horizontal", .double, "左右页边距", .reader),
        ConfigTransferSwitch("reader.padding.vertical", .double, "上下页边距", .reader),
        /// 全局对话高亮样式（JSON Data；按书的 `reader.dialogueHighlight.<bookID>` 属于书籍数据，不迁移）。
        ConfigTransferSwitch("reader.dialogueHighlightDefault", .data, "对话高亮默认样式", .reader)
    ]

    // MARK: 阅读手势与状态栏

    private static let readerInteractionSwitches: [ConfigTransferSwitch] = [
        ConfigTransferSwitch("r_statusBarVisibility", .int, "状态栏显示", .readerInteraction),
        ConfigTransferSwitch("r_statusBarStatus", .int, "系统状态栏模式", .readerInteraction),
        ConfigTransferSwitch("tr_showTime", .bool, "阅读页显示时间", .readerInteraction),
        ConfigTransferSwitch("tr_showBatView", .bool, "阅读页显示电量图标", .readerInteraction),
        ConfigTransferSwitch("tr_showBatLabel", .bool, "阅读页显示电量百分比", .readerInteraction),
        ConfigTransferSwitch("reader.header.fontSize", .double, "状态栏字号", .readerInteraction,
                             validator: doubleIn(Bounds.headerFontSize)),
        ConfigTransferSwitch("reader.header.fontWeight", .double, "状态栏字重", .readerInteraction),
        ConfigTransferSwitch("tr_showCpTitle", .bool, "显示章节名", .readerInteraction),
        ConfigTransferSwitch("tr_showProgress", .bool, "显示章节进度", .readerInteraction),
        ConfigTransferSwitch("tr_showFProgress", .bool, "显示全书进度", .readerInteraction),
        ConfigTransferSwitch("reader.tapZones", .string, "九宫格点按区域", .readerInteraction),
        ConfigTransferSwitch("reader.swipeGesture.showHint", .bool, "滑动手势提示", .readerInteraction),
        ConfigTransferSwitch("reader.swipeGesture.up", .string, "上拉手势动作", .readerInteraction),
        ConfigTransferSwitch("reader.swipeGesture.down", .string, "下拉手势动作", .readerInteraction),
        ConfigTransferSwitch("reader.swipeGesture.left", .string, "左拉手势动作", .readerInteraction),
        ConfigTransferSwitch("reader.swipeGesture.right", .string, "右拉手势动作", .readerInteraction),
        ConfigTransferSwitch("reader.prefetch.forwardCount", .int, "预加载章节数", .readerInteraction,
                             validator: intIn(Bounds.prefetchCount))
    ]

    // MARK: 朗读与听书

    /// 只保留"开关与发音偏好"；`tr_speechHTTPAuthToken` 属于凭据，**永不导出**。
    /// 请求模板与地址虽然可能含私有部署信息，但它们是用户手工配置的朗读偏好，
    /// 同机迁移需要，故保留。
    private static let speechSwitches: [ConfigTransferSwitch] = [
        ConfigTransferSwitch("tr_speakType", .int, "朗读方式", .speech),
        ConfigTransferSwitch("tr_speechRate", .double, "朗读语速", .speech,
                             validator: doubleIn(Bounds.speechRate)),
        ConfigTransferSwitch("tr_speechPitch", .double, "朗读音调", .speech,
                             validator: doubleIn(Bounds.speechPitch)),
        ConfigTransferSwitch("tr_speechVoiceIdentifier", .string, "朗读音色", .speech),
        ConfigTransferSwitch("tr_speechEngine", .int, "朗读引擎", .speech,
                             validator: intIn(Bounds.speechEngine)),
        ConfigTransferSwitch("tr_speechHTTPEndpoint", .string, "在线朗读接口地址", .speech),
        ConfigTransferSwitch("tr_speechHTTPMethod", .string, "在线朗读请求方法", .speech),
        ConfigTransferSwitch("tr_speechHTTPContentType", .string, "在线朗读内容类型", .speech),
        ConfigTransferSwitch("tr_speechHTTPAuthTemplate", .string, "在线朗读鉴权头模板", .speech),
        ConfigTransferSwitch("tr_speechHTTPVoice", .string, "在线朗读默认音色", .speech),
        ConfigTransferSwitch("tr_speechHTTPVoiceListURL", .string, "在线朗读音色表地址", .speech),
        ConfigTransferSwitch("tr_speechHTTPVoiceListCache", .string, "在线朗读音色表缓存", .speech),
        ConfigTransferSwitch("tr_speechHTTPBodyTemplate", .string, "在线朗读请求模板", .speech),
        ConfigTransferSwitch("reader.listening.startPositionPreference", .string, "朗读起始位置", .speech),
        /// 新书朗读初始化配置（Data 类型，Base64 存储）。
        /// 实际存储是 Data（Codable），用 Base64 迁移。
        ConfigTransferSwitch("reader.listening.defaultsForNewBooks", .data, "新书朗读默认配置", .speech),
        ConfigTransferSwitch("com.mtsk.readaloud.pill_edge", .string, "朗读胶囊停靠边", .speech),
        ConfigTransferSwitch("com.mtsk.readaloud.pill_fraction", .double, "朗读胶囊纵向位置", .speech),
        ConfigTransferSwitch("com.mtsk.audiobook.display_mode", .string, "听书界面样式", .speech)
    ]

    // MARK: 书架

    private static let bookshelfSwitches: [ConfigTransferSwitch] = [
        ConfigTransferSwitch("bs_sortType", .string, "书架排序方式", .bookshelf),
        ConfigTransferSwitch("bookshelf.resumeCardMode", .string, "书架顶部续读卡", .bookshelf,
                             validator: stringIn(["followTheme", "show", "hide"])),
        ConfigTransferSwitch("bs_updateType", .string, "书架更新策略", .bookshelf),
        ConfigTransferSwitch(BookshelfRowCustomizationStore.storageKey, .string, "书架自定义", .bookshelf,
                             validator: { value in
                                 guard case .string(let raw) = value else { return false }
                                 return BookshelfRowCustomizationStore.isValidImportRecord(raw)
                             }),
        ConfigTransferSwitch(BookshelfRowCustomizationStore.coverStorageKey, .string, "书封自定义", .bookshelf,
                             validator: { value in
                                 guard case .string(let raw) = value else { return false }
                                 return BookshelfRowCustomizationStore.isValidImportRecord(raw)
                             }),
        ConfigTransferSwitch("bs_notifyOnUpdate", .bool, "新章节通知", .bookshelf),
        ConfigTransferSwitch("bs_showUpdateBadge", .bool, "显示更新标记", .bookshelf),
        ConfigTransferSwitch("bs_tapCoverOpensDetail", .bool, "点击封面进入详情", .bookshelf),
        ConfigTransferSwitch("bs_shiDu", .bool, "屏幕遮罩保护", .bookshelf),
        ConfigTransferSwitch("bookshelf.display.mode", .string, "书架展示方式", .bookshelf),
        ConfigTransferSwitch("bookshelf.active.shelf", .string, "当前书架", .bookshelf),
        ConfigTransferSwitch("bookshelf.filter.finishedOnly", .bool, "仅显示已读完", .bookshelf),
        ConfigTransferSwitch("bookshelf.batchExportFormat", .string, "批量导出格式", .bookshelf),
        ConfigTransferSwitch(HomeImportMenuConfiguration.storageKey, .string, "书架加号菜单", .bookshelf,
                             validator: { value in
                                 guard case .string(let raw) = value else { return false }
                                 return HomeImportMenuConfiguration.isValidEncodedJSON(raw)
                             }),
        /// 自定义分组只是"书架的显示分组"这一个界面偏好，不含书单内容。
        ConfigTransferSwitch("bookshelf.customGroups", .string, "书架自定义分组", .bookshelf)
    ]

    // MARK: 搜索

    private static let searchSwitches: [ConfigTransferSwitch] = [
        ConfigTransferSwitch("search_showHis", .bool, "显示搜索历史", .search),
        ConfigTransferSwitch("search_showRel", .bool, "显示相关推荐", .search),
        ConfigTransferSwitch("search_showFilterTip", .bool, "显示筛选提示", .search),
        ConfigTransferSwitch("search_filterSourceT", .string, "书源类型过滤", .search),
        ConfigTransferSwitch("search_filterResultT", .string, "搜索结果过滤", .search),
        ConfigTransferSwitch("search.prioritizeUsedSources", .bool, "优先使用常用书源", .search),
        ConfigTransferSwitch("search.autoVariantFallback", .bool, "简繁自动补搜", .search)
    ]

    // MARK: 漫画

    private static let comicSwitches: [ConfigTransferSwitch] = [
        ConfigTransferSwitch(ComicReaderSettings.Key.pageTurn, .string, "漫画翻页方式", .comic),
        ConfigTransferSwitch(ComicReaderSettings.Key.reversePageTurnDirection, .bool, "漫画反转翻页方向", .comic),
        ConfigTransferSwitch(ComicReaderSettings.Key.comicBackground, .string, "漫画背景", .comic,
                             validator: stringIn(Set(ComicBackgroundColor.allCases.map(\.rawValue)))),
        ConfigTransferSwitch(ComicReaderSettings.Key.prefetchingEnabled, .bool, "漫画边读边自动缓存", .comic),
        ConfigTransferSwitch(ReaderSwipeDirection.up.storageKey(for: .comic), .string, "漫画上拉手势动作", .comic),
        ConfigTransferSwitch(ReaderSwipeDirection.down.storageKey(for: .comic), .string, "漫画下拉手势动作", .comic),
        ConfigTransferSwitch(ReaderSwipeDirection.left.storageKey(for: .comic), .string, "漫画左拉手势动作", .comic),
        ConfigTransferSwitch(ReaderSwipeDirection.right.storageKey(for: .comic), .string, "漫画右拉手势动作", .comic),
        ConfigTransferSwitch(ComicReaderSettings.Key.chapterFontSize, .double, "漫画章节名字号", .comic,
                             validator: doubleIn(Bounds.fontSize)),
        ConfigTransferSwitch(ComicReaderSettings.Key.chapterFontWeight, .double, "漫画章节名字重", .comic),
        ConfigTransferSwitch(ComicReaderSettings.Key.showChapterTitle, .bool, "漫画显示章节名", .comic),
        ConfigTransferSwitch(ComicReaderSettings.Key.showPageProgress, .bool, "漫画显示章节进度", .comic),
        ConfigTransferSwitch(ComicReaderSettings.Key.showFullProgress, .bool, "漫画显示全书进度", .comic),
        ConfigTransferSwitch(ComicReaderSettings.Key.fastScroll, .bool, "漫画快速滑动", .comic),
        ConfigTransferSwitch(ComicReaderSettings.Key.showDividers, .bool, "漫画显示分隔线", .comic),
        ConfigTransferSwitch(ComicReaderSettings.Key.showScrollIndicator, .bool, "漫画显示滚动指示条", .comic)
    ]

    // MARK: 外观

    private static let appearanceSwitches: [ConfigTransferSwitch] = [
        ConfigTransferSwitch("app.skin", .string, "应用皮肤", .appearance),
        ConfigTransferSwitch("app.appearance", .string, "外观模式", .appearance,
                             validator: stringIn(["system", "day", "night"])),
        ConfigTransferSwitch(HomeDockSettings.modeKey, .int, "悬浮导航栏", .appearance,
                             validator: intIn(0...2)),
        ConfigTransferSwitch(HomeDockSettings.showsTextKey, .bool, "悬浮导航栏显示文字", .appearance),
        ConfigTransferSwitch(HomeDockSettings.searchIndependentKey, .bool, "搜索按钮独立", .appearance),
        ConfigTransferSwitch(HomeDockConfiguration.dockConfigStorageKey, .string, "悬浮导航栏设置", .appearance,
                             validator: { value in
                                 guard case .string(let raw) = value else { return false }
                                 return HomeDockConfiguration.isValidEncodedJSON(raw)
                             })
    ]

    // MARK: 备份与同步（不含账号密码）

    private static let backupSwitches: [ConfigTransferSwitch] = [
        ConfigTransferSwitch("webdav.endpoint", .string, "WebDAV 服务器地址", .backup),
        ConfigTransferSwitch("webdav.username", .string, "WebDAV 用户名", .backup),
        ConfigTransferSwitch("webdav.autoSync", .bool, "WebDAV 自动同步", .backup),
        ConfigTransferSwitch("webdav.autoSyncIntervalHours", .int, "WebDAV 同步间隔", .backup,
                             validator: intIn(Bounds.syncIntervalHours)),
        ConfigTransferSwitch("webdav.restoreStrategy", .string, "恢复合并策略", .backup),
        ConfigTransferSwitch("icloud.backup.automatic", .bool, "iCloud 自动备份", .backup),
        ConfigTransferSwitch("icloud.backup.includeLocalBooks", .bool, "备份包含本地书籍", .backup),
        ConfigTransferSwitch("icloud.backup.intervalHours", .int, "iCloud 备份间隔", .backup,
                             validator: intIn(Bounds.syncIntervalHours)),
        ConfigTransferSwitch("autoCloud", .bool, "阅读进度自动上传", .backup),
        ConfigTransferSwitch("incCloud", .bool, "阅读进度增量同步", .backup)
    ]

    // MARK: 界面

    private static let interfaceSwitches: [ConfigTransferSwitch] = [
        ConfigTransferSwitch("home.showReadingProgressCard", .bool, "首页显示阅读进度", .interface),
        ConfigTransferSwitch("sourceCheck.showBanner", .bool, "显示书源检测横幅", .interface),
        ConfigTransferSwitch("discover.displayMode", .string, "发现页展示模式", .interface,
                             validator: stringIn(["followTheme", "list", "curated"])),
        ConfigTransferSwitch("dengxia.discover.listGrid", .bool, "发现页列表/网格", .interface),
        ConfigTransferSwitch(SiteManagerSortMode.storageKey, .string, "书源管理排序方式", .interface,
                             validator: stringIn(Set(SiteManagerSortMode.allCases.map(\.rawValue)))),
        ConfigTransferSwitch(DrawerMenuConfiguration.storageKey, .string, "侧滑菜单配置", .interface,
                             validator: { value in
                                 guard case .string(let json) = value else { return false }
                                 return DrawerMenuConfiguration.isValidEncodedJSON(json)
                             })
    ]

    // MARK: 刻意排除

    /// 这些键虽然也叫"开关"，但属于账号、凭据、隐私或一次性状态，**不随配置迁移**。
    ///
    /// 单元测试会逐一核对；若某个键其实应当迁移，从本数组移出并登记到 `switches`。
    static let excludedKeys: Set<String> = [
        // 登录凭据：导出即泄露。
        "tr_speechHTTPAuthToken",
        // 内容数据与一次性状态，迁移过来要么泄露隐私、要么让新设备跳过必要流程。
        "app.announcements.lastReadID",      // 公告已读位置
        "mtsk.search.history",               // 搜索历史
        "reader.tutorial.completed",         // 阅读引导进度
        "webdav.lastAutoSyncAt",             // 上次同步时刻
        "webdav.sync.history",               // 同步日志
        "webdav.retry.queue",                // 待重试队列
        "mtsk.backup.lastExportAt",          // 上次导出时刻
        "rss.subscriptions",                 // RSS 订阅内容
        "rss.articles",                      // RSS 文章内容
        "reader.bookmarks",                  // 书签
        "bs_pinnedBookIDs",                  // 书架置顶的书（属于书架内容）
        "app.theme.favorites",               // 主题广场本机收藏的主题 ID（可能含本地导入主题）
        ReaderCatalogDismissDirectionPreference.storageKey, // 各主题本机目录返回方向（第一阶段仅限本机，不随配置/主题包迁移）
        // 诊断、额度与实验开关。
        "com.mtsk.speech.official_listening_quota.v1",
        "com.mtsk.speech.role-analysis.v1",
        "com.mtsk.speech.director.context.enabled.v1",
        "reader.contentFilter.v1",
        "mtsk.cookie.store",
        // 旧版键：仅用于读取历史备份与首次启动迁移，不再面向用户。
        "r_popGestureType",
        ReaderPopGestureMode.comicPopGestureKey
    ]

    // MARK: 校验工具

    private static func intIn(_ range: ClosedRange<Int>) -> @Sendable (ConfigTransferValue) -> Bool {
        { value in
            guard case .int(let number) = value else { return false }
            return range.contains(number)
        }
    }

    private static func doubleIn(_ range: ClosedRange<Double>) -> @Sendable (ConfigTransferValue) -> Bool {
        { value in
            guard case .double(let number) = value else { return false }
            return number.isFinite && range.contains(number)
        }
    }

    private static func stringIn(_ allowed: Set<String>) -> @Sendable (ConfigTransferValue) -> Bool {
        { value in
            guard case .string(let text) = value else { return false }
            return allowed.contains(text)
        }
    }

    // MARK: 键 → 分组映射

    static func group(for key: String) -> ConfigTransferGroup? {
        switchesByKey[key]?.group
    }

    static func title(for key: String) -> String {
        switchesByKey[key]?.title ?? key
    }
}
