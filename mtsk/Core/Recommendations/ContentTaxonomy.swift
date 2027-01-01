import Foundation

/// 一级频道（6 类）。
enum ContentChannel: String, Codable, CaseIterable, Identifiable, Sendable {
    case male = "男频"
    case female = "女频"
    case acg = "二次元·轻小说"
    case publishing = "出版·人文"
    case comic = "漫画"
    case audio = "有声听书"

    var id: String { rawValue }

    var shortLabel: String {
        switch self {
        case .male: return "男频"
        case .female: return "女频"
        case .acg: return "二次元"
        case .publishing: return "出版"
        case .comic: return "漫画"
        case .audio: return "听书"
        }
    }
}

/// 独立性向 / CP 取向维度（覆盖晋江、长佩、番茄、书旗等高占比分类，避免与普通言情混推串味）。
enum ContentOrientation: String, Codable, CaseIterable, Identifiable, Sendable {
    case pureLove = "纯爱"
    case yuri = "百合"
    case noCP = "无CP"
    case matriarchy = "女尊"

    var id: String { rawValue }

    /// 是否属于高敏感专向（非偏好读者应主动降权防串味；`noCP` 为中性偏好不惩罚）。
    var requiresExplicitPreference: Bool {
        switch self {
        case .pureLove, .yuri, .matriarchy:
            return true
        case .noCP:
            return false
        }
    }
}

/// 二级标准题材（21 类，融合起点/番茄/晋江/飞卢/七猫/纵横/17K/SF/刺猬猫/长佩/书旗 11 站分类），
/// 并附带到旧 11 桶（`BookRecommendationGenre`）的确定性映射。
enum StandardGenre: String, Codable, CaseIterable, Identifiable, Sendable {
    case xuanhuan = "玄幻"
    case fantasy = "奇幻"
    case wuxia = "武侠"
    case xianxia = "仙侠"
    case urban = "都市"
    case realism = "现实"
    case romance = "言情"
    case ancientRomance = "古言"
    case fantasyRomance = "幻想言情"
    case youthRomance = "浪漫青春"
    case history = "历史"
    case scifi = "科幻"
    case mystery = "悬疑推理"
    case military = "军事谍战"
    case gaming = "游戏竞技"
    case sports = "体育"
    case infinite = "诸天无限"
    case lightNovel = "轻小说同人"
    case shortStory = "短篇"
    case comic = "漫画"
    case publishing = "出版社科"

    var id: String { rawValue }

    var defaultChannel: ContentChannel {
        switch self {
        case .xuanhuan, .fantasy, .wuxia, .xianxia, .urban, .realism, .history, .scifi, .mystery, .military, .gaming, .sports, .infinite:
            return .male
        case .romance, .ancientRomance, .fantasyRomance, .youthRomance, .shortStory:
            return .female
        case .lightNovel:
            return .acg
        case .comic:
            return .comic
        case .publishing:
            return .publishing
        }
    }

    /// 到旧 11 桶（`BookRecommendationGenre`）的确定性映射，保持旧画像与旧 UI 100% 兼容。
    var legacyBucket: String {
        switch self {
        case .xuanhuan, .fantasy, .infinite: return "玄幻"
        case .wuxia, .xianxia: return "仙侠"
        case .urban, .realism: return "都市"
        case .romance, .ancientRomance, .fantasyRomance, .youthRomance: return "言情"
        case .history: return "历史"
        case .scifi: return "科幻"
        case .mystery: return "悬疑"
        case .military: return "军事"
        case .gaming, .sports: return "游戏"
        case .lightNovel, .comic: return "动漫"
        case .shortStory, .publishing: return "出版"
        }
    }
}

struct TaxonomyMatch: Equatable, Sendable {
    let channel: ContentChannel
    let genre: StandardGenre
    let confidence: Double
}

struct ContentTaxonomyResult: Equatable, Sendable {
    let channels: [ContentChannel: Double]
    let genres: [TaxonomyMatch]
    let subtags: [String]
    let orientations: Set<ContentOrientation>

    init(
        channels: [ContentChannel: Double],
        genres: [TaxonomyMatch],
        subtags: [String],
        orientations: Set<ContentOrientation> = []
    ) {
        self.channels = channels
        self.genres = genres
        self.subtags = subtags
        self.orientations = orientations
    }
}

/// 统一两级内容分类树 + 独立性向维度 + 三级细分流派标签 + 跨 11 站复合/时空消歧（纯 Foundation）。
/// - 中性母题「穿越 / 重生」不再硬绑玄幻，必须结合协同词判定；无协同词时不强打错标。
/// - 结果按 `(sourceType, category, desc.prefix(240))` 线程安全缓存（上限 4,096）。
enum ContentTaxonomy {
    static let maxCacheEntries = 4_096
    static let legacyBucketOrder: [String] = [
        "玄幻", "仙侠", "都市", "言情", "科幻", "历史", "悬疑", "军事", "游戏", "动漫", "出版"
    ]
    private static let standardGenreRank: [StandardGenre: Int] = Dictionary(
        uniqueKeysWithValues: StandardGenre.allCases.enumerated().map { ($1, $0) }
    )
    private static let legacyBucketRank: [String: Int] = Dictionary(
        uniqueKeysWithValues: legacyBucketOrder.enumerated().map { ($1, $0) }
    )

    struct GenreRule: Sendable {
        let genre: StandardGenre
        let keywords: [String]
    }

    /// 21 类标准题材词表（融合 11 站命名，已收窄「虚拟/轮回」等宽泛词，移除中性母题「穿越/重生」）。
    static let genreRules: [GenreRule] = [
        GenreRule(genre: .xuanhuan, keywords: ["玄幻", "东方玄幻", "传统玄幻", "玄幻脑洞", "异世大陆", "异界大陆", "斗气", "高武世界", "王朝争霸", "异世争霸"]),
        GenreRule(genre: .fantasy, keywords: ["奇幻", "西方奇幻", "剑与魔法", "史诗奇幻", "另类幻想", "神秘幻想", "现代魔法", "魔幻", "巫师", "领主贵族", "dnd", "克苏鲁"]),
        GenreRule(genre: .wuxia, keywords: ["武侠", "传统武侠", "武侠幻想", "武侠同人", "国术无双", "国术古武", "古武未来", "浪子异侠", "江湖侠情", "武林"]),
        GenreRule(genre: .xianxia, keywords: ["仙侠", "修仙", "修真", "古典仙侠", "东方仙侠", "奇幻仙侠", "幻想修仙", "修真文明", "神话修真", "现代修真", "剑修", "飞升", "宗门", "洪荒", "封神"]),
        GenreRule(genre: .urban, keywords: ["都市", "都市生活", "都市日常", "都市脑洞", "都市高武", "都市异能", "异术超能", "都市修真", "都市种田", "都市高手", "都市激战", "商战职场", "职场", "商战", "神豪", "文娱", "娱乐明星", "战神赘婿", "官场", "武道"]),
        GenreRule(genre: .realism, keywords: ["现实", "现实主义", "现实题材", "现实生活", "现实情感", "现实故事", "人间百态", "社会生活", "社会百态", "时代叙事", "家庭伦理", "婚姻家庭", "乡土", "乡村生活", "乡村", "行业人生", "家与情感"]),
        GenreRule(genre: .romance, keywords: ["现代言情", "现言", "言情", "现言脑洞", "现言甜宠", "现言复仇", "豪门总裁", "总裁豪门", "豪门世家", "婚恋", "职场婚恋", "婚恋情缘", "甜宠", "虐恋", "民国言情", "民国情缘", "年代文", "年代重生", "年代种田", "先婚后爱", "追妻火葬场"]),
        GenreRule(genre: .ancientRomance, keywords: ["古代言情", "古言", "古言脑洞", "古风世情", "古装言情", "古典架空", "古代情缘", "宫斗", "宅斗", "宫闱宅斗", "嫡女", "皇后", "王爷", "世子", "郡主", "穿书古言", "经商种田", "种田经商", "穿越奇情", "古代重生"]),
        GenreRule(genre: .fantasyRomance, keywords: ["幻想言情", "玄幻言情", "仙侠奇缘", "科幻空间", "幻言", "星际恋歌", "魔法幻情", "仙侣奇缘", "古典仙缘", "异族恋情", "无限快穿", "时空快穿", "快穿系统", "玄幻女强"]),
        GenreRule(genre: .youthRomance, keywords: ["浪漫青春", "青春校园", "青春甜宠", "青春纯爱", "青春疼痛", "青春虐恋", "校园青春", "校园言情", "校园风云", "叛逆成长", "青春日常", "青春文学", "现代/青春", "菁菁校园"]),
        GenreRule(genre: .history, keywords: ["历史", "架空历史", "历史古代", "历史脑洞", "穿越历史", "两宋元明", "秦汉三国", "两晋隋唐", "上古先秦", "清史民国", "五代十国", "外国历史", "历史传记", "三国", "唐朝", "宋代", "明朝", "清朝", "秦汉", "权谋"]),
        GenreRule(genre: .scifi, keywords: ["科幻", "科幻末世", "末世危机", "末日求生", "未来世界", "未来幻想", "未来时空", "星际文明", "星际科幻", "星际战争", "星际机甲", "时空穿梭", "进化变异", "超级科技", "超黑科技", "古武机甲", "赛博朋克", "废土", "硬科幻", "太空歌剧"]),
        GenreRule(genre: .mystery, keywords: ["悬疑", "悬疑灵异", "悬疑推理", "悬疑脑洞", "悬疑惊悚", "女频悬疑", "推理侦探", "侦探推理", "恐怖灵异", "恐怖悬疑", "奇闻异事", "灵异未知", "诡异神秘", "规则怪谈", "怪谈", "灵异民俗", "惊悚", "刑侦", "盗墓", "奇门秘术", "风水秘术"]),
        GenreRule(genre: .military, keywords: ["军事", "军事战争", "战争幻想", "抗战烽火", "抗战谍战", "谍战特工", "特种军旅", "军旅生涯", "现代军事", "现代战争", "军事文学", "战史风云", "抗战", "谍战", "特种兵", "兵王"]),
        GenreRule(genre: .gaming, keywords: ["游戏", "游戏异界", "游戏竞技", "游戏脑洞", "游戏系统", "游戏主播", "虚拟网游", "全息网游", "网游情缘", "网游电竞", "电子竞技", "电竞", "棋牌桌游"]),
        GenreRule(genre: .sports, keywords: ["体育", "体育竞技", "体育赛事", "篮球运动", "篮球风云", "足球运动", "天下足球", "篮坛", "足球", "篮球", "nba", "网球", "田径", "运动竞技"]),
        GenreRule(genre: .infinite, keywords: ["诸天", "诸天无限", "诸天万界", "无限流", "无限恐怖", "主神空间", "轮回者", "副本", "综漫", "快穿"]),
        GenreRule(genre: .lightNovel, keywords: ["轻小说", "二次元", "n次元", "衍生同人", "同人衍生", "同人小说", "动漫同人", "动漫衍生", "影视同人", "影视衍生", "小说同人", "游戏同人", "男频衍生", "女频衍生", "衍生言情", "免费同人", "原生幻想", "日轻", "宅系小说", "轻幻想", "萌系变身"]),
        GenreRule(genre: .shortStory, keywords: ["短篇", "短篇小说", "短故事", "短佩", "古今奇谭", "生活随笔", "奇妙物语"]),
        GenreRule(genre: .comic, keywords: ["漫画", "条漫", "韩漫", "日漫", "国漫", "彩漫"]),
        GenreRule(genre: .publishing, keywords: ["出版", "文学", "散文", "人物传记", "传记", "经管", "社科", "历史读物", "人文博览", "哲学", "心理学", "名著", "外国文学", "美文游记"])
    ]

    /// 跨站复合类名与晋江/长佩时空类名拆解规则（仅匹配 category 字段，避免简介误触发）。
    private static let compositeCategoryRules: [(pattern: String, genres: [StandardGenre], channelBoost: ContentChannel?)] = [
        ("玄幻奇幻", [.xuanhuan, .fantasy], nil),
        ("武侠仙侠", [.wuxia, .xianxia], nil),
        ("仙侠武侠", [.xianxia, .wuxia], nil),
        ("武侠修真", [.wuxia, .xianxia], nil),
        ("历史军事", [.history, .military], .male),
        ("军事历史", [.military, .history], .male),
        ("历史武侠", [.history, .wuxia], nil),
        ("科幻网游", [.scifi, .gaming], .male),
        ("科幻无限", [.scifi, .infinite], nil),
        ("游戏体育", [.gaming, .sports], .male),
        ("都市言情", [.urban, .romance], nil),
        ("都市高武", [.urban, .xuanhuan], .male),
        ("都市青春", [.urban, .youthRomance], nil),
        ("玄幻言情", [.fantasyRomance, .xuanhuan], .female),
        ("仙侠奇缘", [.fantasyRomance, .xianxia], .female),
        ("科幻空间", [.fantasyRomance, .scifi], .female),
        ("衍生言情", [.lightNovel, .romance], .female),
        ("女频衍生", [.lightNovel], .female),
        ("男频衍生", [.lightNovel], .male),
        ("男频悬疑", [.mystery], .male),
        ("女频悬疑", [.mystery], .female)
    ]

    /// 独立性向 / CP 识别规则：严格区分「明确分类标签」与「简介文本」，
    /// 避免简介中「培育百合花」等普通词义误判性向、串改频道或触发排序降权。
    private struct OrientationRule: Sendable {
        let orientation: ContentOrientation
        /// 分类字段直接命中的明确标签。
        let categoryKeywords: [String]
        /// 简介中几乎无日常歧义的网文专有词。
        let strongDescKeywords: [String]
        /// 简介中有日常词义的模糊词（需剔除普通短语且存在协同信号才命中）。
        let ambiguousDescKeywords: [String]
        /// 模糊词在简介中的日常普通短语排除表。
        let excludedDescPhrases: [String]
        /// 模糊词在简介中生效所需的网文/情感协同信号。
        let cooccurrenceCues: [String]
    }

    private static let orientationRules: [OrientationRule] = [
        OrientationRule(
            orientation: .pureLove,
            categoryKeywords: ["纯爱", "双男主", "耽美", "bl", "主攻", "主受", "现代纯恋", "古代纯恋", "幻想纯恋"],
            strongDescKeywords: ["双男主", "耽美", "bl", "主攻", "主受", "现代纯恋", "古代纯恋", "幻想纯恋"],
            ambiguousDescKeywords: ["纯爱"],
            excludedDescPhrases: ["单纯爱", "纯爱片", "纯爱电影"],
            cooccurrenceCues: ["攻", "受", "甜宠", "cp", "强强", "年下", "年上", "情缘", "竹马", "言情", "1v1", "恋爱"]
        ),
        OrientationRule(
            orientation: .yuri,
            categoryKeywords: ["百合", "双女主", "gl", "百合之恋", "橘里橘气"],
            strongDescKeywords: ["双女主", "gl", "百合之恋", "橘里橘气"],
            ambiguousDescKeywords: ["百合"],
            excludedDescPhrases: ["百合花", "野百合", "干百合", "鲜百合", "百合干", "百合粉", "百合粥", "百合汤", "百合莲子", "莲子百合", "百合园", "百合瓣", "百合香"],
            cooccurrenceCues: ["甜宠", "恋爱", "暗恋", "cp", "互攻", "贴贴", "女友", "女朋友", "妻妻", "女主", "情缘", "言情", "1v1"]
        ),
        OrientationRule(
            orientation: .noCP,
            categoryKeywords: ["无cp", "无男主", "无女主"],
            strongDescKeywords: ["无cp"],
            ambiguousDescKeywords: [],
            excludedDescPhrases: [],
            cooccurrenceCues: []
        ),
        OrientationRule(
            orientation: .matriarchy,
            categoryKeywords: ["女尊", "女尊王朝", "女尊女强", "男生子"],
            strongDescKeywords: ["女尊王朝", "女尊女强", "男生子"],
            ambiguousDescKeywords: ["女尊"],
            excludedDescPhrases: [],
            cooccurrenceCues: ["夫郎", "妻主", "男卑", "女强", "女皇", "后宫", "男宠"]
        )
    ]

    /// 显式频道信号词：性向类信号改由已消歧的 `orientations` 单一来源提供，避免绕过消歧逻辑；
    /// 「女生/马甲」等易在普通简介出现的词仅检查分类字段。
    private static let categoryOnlyFemaleChannelCues = ["女频", "女生", "马甲"]
    private static let femaleChannelCues = [
        "言情", "古言", "现言", "宫斗", "宅斗", "甜宠", "大女主", "豪门总裁",
        "总裁豪门", "先婚后爱", "追妻", "奇缘", "浪漫青春", "幻想言情", "玄幻言情", "科幻空间",
        "团宠", "萌宝", "年代文", "年代重生", "知青", "真假千金", "晋江", "长佩"
    ]
    private static let maleChannelCues = [
        "男频", "男生", "战神", "赘婿", "兵王", "多女主", "高武", "神豪", "王朝争霸", "无敌流", "苟道"
    ]

    /// 82 个高频三级细分流派标签（覆盖 11 站核心子分类与热词）。
    static let subtagCatalog: [(name: String, keywords: [String])] = [
        ("克苏鲁", ["克苏鲁", "旧日", "不可名状", "san值"]),
        ("规则怪谈", ["规则怪谈", "怪谈"]),
        ("赛博朋克", ["赛博朋克", "赛博", "义体"]),
        ("种田基建", ["种田", "基建", "领主建设", "经商种田", "都市种田", "空间种田"]),
        ("凡人流", ["凡人流", "散修", "稳健修仙"]),
        ("系统", ["系统", "金手指", "面板"]),
        ("甜宠", ["甜宠", "蜜爱甜宠", "现言甜宠", "青春甜宠", "团宠"]),
        ("先婚后爱", ["先婚后爱", "闪婚", "契约婚姻"]),
        ("年代文", ["年代文", "年代重生", "年代种田", "七零", "八零", "九零", "知青"]),
        ("刑侦", ["刑侦", "法医", "破案", "重案"]),
        ("硬科幻", ["硬科幻", "天体", "物理", "量子"]),
        ("无限流", ["无限流", "主神空间", "轮回者", "无限恐怖", "无限快穿"]),
        ("权谋", ["权谋", "朝堂", "帝王心术", "权谋天下"]),
        ("宫斗宅斗", ["宫斗", "宅斗", "宫闱宅斗", "侯府", "深宫"]),
        ("经管传记", ["经管", "传记", "回忆录", "商业史"]),
        ("废土末世", ["废土", "末世", "末日求生", "丧尸", "末日"]),
        ("星际机甲", ["星际", "机甲", "虫族", "战舰", "古武机甲"]),
        ("诡异悬疑", ["诡异", "民俗", "风水", "恐怖复苏", "诡秘惊险", "民间奇谈"]),
        ("灵气复苏", ["灵气复苏", "高武", "异能觉醒", "都市高武"]),
        ("都市异能", ["都市异能", "异术超能", "超能力"]),
        ("都市修真", ["都市修真", "现代修真"]),
        ("无敌流", ["无敌", "满级", "开局无敌"]),
        ("苟道稳健", ["苟道", "长生", "稳健"]),
        ("家族修仙", ["家族修仙", "宗门经营"]),
        ("洪荒封神", ["洪荒", "封神", "西游", "上古神话"]),
        ("传统武侠", ["传统武侠", "武侠幻想", "江湖", "侠客"]),
        ("国术古武", ["国术", "古武", "武道", "武林"]),
        ("王朝争霸", ["王朝争霸", "异世争霸", "争霸天下"]),
        ("史诗奇幻", ["史诗奇幻", "剑与魔法", "西方奇幻"]),
        ("超级科技", ["超级科技", "超黑科技", "黑科技", "科研"]),
        ("时空穿梭", ["时空穿梭", "时间循环", "平行世界"]),
        ("文娱明星", ["文娱", "娱乐圈", "娱乐明星", "明星娱乐", "星光璀璨", "影帝", "作曲"]),
        ("职场商战", ["职场", "商战", "金融", "创业", "商业大亨"]),
        ("官场仕途", ["官场", "仕途", "宦海"]),
        ("乡村乡土", ["乡村", "乡土", "农村", "山村"]),
        ("神豪", ["神豪", "返现"]),
        ("战神赘婿", ["战神", "赘婿", "龙王"]),
        ("神医", ["神医", "医术", "妙手"]),
        ("盗墓鉴宝", ["盗墓", "鉴宝", "寻宝探险", "夺宝探险"]),
        ("玄学风水", ["玄学", "奇门秘术", "风水秘术", "算命"]),
        ("学霸科技", ["学霸", "科研", "实验室"]),
        ("校园青春", ["校园", "青春", "暗恋", "学长", "青梅竹马"]),
        ("破镜重圆", ["破镜重圆"]),
        ("追妻火葬场", ["追妻火葬场", "追妻", "追夫火葬场"]),
        ("虐恋情深", ["虐恋", "be", "虐心婚恋", "青春虐恋"]),
        ("大女主", ["大女主", "女强", "清醒独立", "女性成长"]),
        ("真假千金", ["真假千金", "豪门千金"]),
        ("马甲文", ["马甲", "掉马"]),
        ("打脸逆袭", ["打脸逆袭", "打脸", "逆袭", "扮猪吃虎"]),
        ("快穿", ["快穿", "穿书", "时空快穿"]),
        ("穿书女配", ["女配", "炮灰逆袭", "反派"]),
        ("兽世星际", ["兽世", "abo", "哨向"]),
        ("萌宝养崽", ["萌宝", "带球跑", "养崽文", "萌娃"]),
        ("民国情缘", ["民国", "民国旧影", "清穿民国"]),
        ("白月光替身", ["白月光", "替身"]),
        ("救赎病娇", ["救赎", "病娇", "偏执"]),
        ("强强万人迷", ["强强", "万人迷", "相爱相杀"]),
        ("三国秦汉", ["三国", "秦末", "汉末", "大秦", "秦汉三国"]),
        ("两晋隋唐", ["大唐", "隋唐", "大明", "大宋", "两宋元明", "两晋隋唐"]),
        ("抗战谍战", ["抗战", "谍战", "特工", "潜伏"]),
        ("第四天灾", ["第四天灾", "玩家"]),
        ("幕后黑手", ["幕后黑手", "造物主"]),
        ("迪化", ["迪化", "误解"]),
        ("模拟器", ["模拟器", "人生模拟"]),
        ("御兽", ["御兽", "宠兽", "召唤师"]),
        ("炼丹符箓", ["炼丹", "阵法", "符箓"]),
        ("巫师", ["巫师", "魔药", "真理"]),
        ("诡秘", ["诡秘", "序列", "魔药途径"]),
        ("脑洞爽文", ["脑洞", "爽文", "都市脑洞", "玄幻脑洞"]),
        ("搞笑吐槽", ["搞笑", "吐槽", "沙雕", "幽默"]),
        ("直播奶爸", ["直播", "奶爸", "多女主"]),
        ("原生幻想", ["原生幻想", "轻小说", "轻幻想", "变身"]),
        ("综漫同人", ["综漫", "动漫同人", "动漫衍生", "火影", "海贼", "宝可梦", "斗罗"]),
        ("影视小说衍生", ["影视同人", "影视衍生", "小说同人", "古典衍生", "游戏同人"]),
        ("治愈日常", ["治愈", "日常", "恋爱日常", "美食", "慢生活"]),
        ("心理哲学", ["心理学", "哲学", "思维模型"]),
        ("推理探案", ["本格", "社会派", "密室", "侦探", "悬疑探险"]),
        ("电竞网游", ["电竞", "lol", "王者", "全息网游", "虚拟网游", "游戏异界"]),
        ("篮球足球", ["篮球", "足球", "nba", "篮坛", "体育赛事"]),
        ("短故事", ["短故事", "短篇", "短佩", "古今奇谭"]),
        ("热血国漫", ["国漫", "热血漫", "条漫"]),
        ("有声广播", ["广播剧", "有声书", "评书", "相声"])
    ]

    /// 上下文协同消歧：当文本出现中性母题「穿越/重生」时，按协同词归类；无协同词返回空。
    private static let neutralMotifs = ["穿越", "重生"]
    private static let disambiguationRules: [(genre: StandardGenre, cues: [String])] = [
        (.ancientRomance, ["古言", "宫斗", "宅斗", "嫡女", "王爷", "世子", "郡主", "皇后", "娘娘", "侯府", "王妃"]),
        (.history, ["朝代", "架空", "权谋", "王朝", "三国", "唐朝", "宋代", "明朝", "清朝", "皇帝", "史书", "科举"]),
        (.wuxia, ["武侠", "江湖", "武林", "侠客", "门派", "剑客", "大侠"]),
        (.xianxia, ["修仙", "灵气", "宗门", "飞升", "仙侠", "修真", "筑基", "金丹", "元婴"]),
        (.xuanhuan, ["玄幻", "异世", "斗气", "异界", "神格", "武魂"]),
        (.fantasy, ["魔法", "骑士", "巫师", "巨龙", "领主"]),
        (.youthRomance, ["校园", "青春", "暗恋", "学长", "青梅竹马"]),
        (.romance, ["总裁", "豪门", "甜宠", "年代", "先婚后爱", "婚恋", "追妻", "七零", "八零", "九零"]),
        (.urban, ["都市", "职场", "文娱", "神豪", "商业", "高武", "战神"]),
        (.scifi, ["星际", "机甲", "赛博", "末世", "废土", "科幻"])
    ]

    @inline(__always)
    private static func isASCIILetter(_ byte: UInt8) -> Bool {
        (65...90).contains(byte) || (97...122).contains(byte)
    }

    /// 匹配词表关键词：短纯 ASCII 词（如 `bl`/`gl`/`be`/`lol`/`abo`/`dnd`/`nba`）要求 ASCII 词边界，
    /// 避免误命中 `public`/`global`/`before` 等普通英文单词。纯 UTF-8 字节判断，零 CharacterSet 桥接开销。
    private static func containsKeyword(_ text: String, keyword: String) -> Bool {
        let keyBytes = keyword.utf8
        guard !keyBytes.isEmpty else { return false }
        let isShortASCII = keyBytes.count <= 4 && keyBytes.allSatisfy(isASCIILetter)
        guard isShortASCII else {
            return text.contains(keyword)
        }
        var searchStart = text.startIndex
        while let range = text.range(of: keyword, range: searchStart..<text.endIndex) {
            let leftIsLetter: Bool = {
                guard range.lowerBound > text.startIndex else { return false }
                let prevIdx = text.utf8.index(before: range.lowerBound)
                return isASCIILetter(text.utf8[prevIdx])
            }()
            let rightIsLetter: Bool = {
                guard range.upperBound < text.endIndex else { return false }
                return isASCIILetter(text.utf8[range.upperBound])
            }()
            if !leftIsLetter && !rightIsLetter {
                return true
            }
            searchStart = range.upperBound
        }
        return false
    }

    /// 判断某条性向规则是否匹配：分类字段直接认标签；简介字段区分无歧义专有词与需协同信号验证的模糊词。
    private static func matchesOrientation(
        _ rule: OrientationRule,
        categoryText: String,
        descText: String,
        combined: String
    ) -> Bool {
        if rule.categoryKeywords.contains(where: { containsKeyword(categoryText, keyword: $0) }) {
            return true
        }
        guard !descText.isEmpty else { return false }
        if rule.strongDescKeywords.contains(where: { containsKeyword(descText, keyword: $0) }) {
            return true
        }
        guard !rule.ambiguousDescKeywords.isEmpty else { return false }
        var scrubbedDesc = descText
        for phrase in rule.excludedDescPhrases where scrubbedDesc.contains(phrase) {
            scrubbedDesc = scrubbedDesc.replacingOccurrences(of: phrase, with: " ")
        }
        guard rule.ambiguousDescKeywords.contains(where: { containsKeyword(scrubbedDesc, keyword: $0) }) else {
            return false
        }
        return rule.cooccurrenceCues.contains(where: { containsKeyword(combined, keyword: $0) })
    }

    private static func subtagName(for orientation: ContentOrientation) -> String {
        switch orientation {
        case .pureLove: return "纯爱双男主"
        case .yuri: return "百合双女主"
        case .noCP: return "无CP"
        case .matriarchy: return "女尊"
        }
    }

    private static let cacheLock = NSLock()
    private static var cache: [String: ContentTaxonomyResult] = [:]

    static func classify(category: String?, description: String? = nil, sourceType: String? = nil) -> ContentTaxonomyResult {
        let categoryText = (category ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let descText = String((description ?? "").prefix(240)).lowercased()
        let typeText = (sourceType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        guard !categoryText.isEmpty || !descText.isEmpty || typeText == "comic" || typeText == "audio" else {
            return ContentTaxonomyResult(channels: [:], genres: [], subtags: [], orientations: [])
        }

        let cacheKey = "\(typeText)\u{1F}\(categoryText)\u{1F}\(descText)"
        cacheLock.lock()
        if let hit = cache[cacheKey] {
            cacheLock.unlock()
            return hit
        }
        cacheLock.unlock()

        let combined = categoryText + " " + descText
        var genreScores: [StandardGenre: Double] = [:]
        var channelBoosts: [ContentChannel: Double] = [:]

        // 1. 跨站复合大类直接拆解（仅匹配分类字段）；记录主类与被主类显式归属的副类，
        // 避免第 2 步宽泛子串（如「仙侠奇缘」里的「仙侠」）将副类强抬到 1.0 覆盖主类优先级。
        var compositePrimaryGenres: Set<StandardGenre> = []
        var compositeSecondaryGenres: Set<StandardGenre> = []
        for rule in compositeCategoryRules where categoryText.contains(rule.pattern) {
            for (offset, genre) in rule.genres.enumerated() {
                if offset == 0 {
                    compositePrimaryGenres.insert(genre)
                    genreScores[genre] = max(genreScores[genre] ?? 0, 1.0)
                } else {
                    compositeSecondaryGenres.insert(genre)
                    genreScores[genre] = max(genreScores[genre] ?? 0, 0.75)
                }
            }
            if let boost = rule.channelBoost {
                channelBoosts[boost] = max(channelBoosts[boost] ?? 0, 1.0)
            }
        }
        compositeSecondaryGenres.subtract(compositePrimaryGenres)

        // 2. 21 类标准题材规则匹配
        for rule in genreRules {
            var score = 0.0
            for keyword in rule.keywords {
                if containsKeyword(categoryText, keyword: keyword) {
                    score += 1.0
                    if score >= 1.0 { break }
                } else if containsKeyword(descText, keyword: keyword) {
                    score += 0.3
                    if score >= 1.0 { break }
                }
            }
            if score >= 0.3 {
                let capped = compositeSecondaryGenres.contains(rule.genre) ? min(0.75, score) : min(1.0, score)
                genreScores[rule.genre] = max(genreScores[rule.genre] ?? 0, capped)
            }
        }

        // 3. 独立性向 / CP 维度识别（明确分类标签与简介协同证据分离）
        var orientations: Set<ContentOrientation> = []
        for rule in orientationRules where matchesOrientation(rule, categoryText: categoryText, descText: descText, combined: combined) {
            orientations.insert(rule.orientation)
        }
        /// 仅情感专向（纯爱/百合/女尊）代表言情/女频强信号；`noCP` 为中性取向，不单独决定言情题材或女频频道。
        let hasRomanticOrientation = orientations.contains(where: \.requiresExplicitPreference)

        // 4. 晋江 / 长佩时空分类补齐（如「近代现代」「古色古香」「幻想未来」）
        if categoryText.contains("近代现代") || categoryText.contains("现代/") {
            let isExplicitRomance = hasRomanticOrientation || categoryText.contains("言情")
            let target: StandardGenre = (categoryText.contains("青春") || descText.contains("校园"))
                ? .youthRomance
                : (isExplicitRomance ? .romance : .urban)
            genreScores[target] = max(genreScores[target] ?? 0, isExplicitRomance ? 1.0 : 0.85)
        }
        if categoryText.contains("古色古香") || categoryText.contains("古代/") {
            let isExplicitRomance = hasRomanticOrientation || categoryText.contains("言情")
            let target: StandardGenre = (isExplicitRomance || descText.contains("宫斗"))
                ? .ancientRomance : .history
            genreScores[target] = max(genreScores[target] ?? 0, isExplicitRomance ? 1.0 : 0.85)
        }
        if categoryText.contains("幻想未来") || categoryText.contains("幻想/") {
            let isExplicitRomance = hasRomanticOrientation || categoryText.contains("言情")
            let target: StandardGenre = isExplicitRomance ? .fantasyRomance : .scifi
            genreScores[target] = max(genreScores[target] ?? 0, isExplicitRomance ? 1.0 : 0.85)
        }

        // 5. 中性母题消歧：仅当出现「穿越/重生」且存在明确协同词时补强对应题材，不强塞玄幻。
        let hasNeutralMotif = neutralMotifs.contains { combined.contains($0) }
        if hasNeutralMotif {
            for rule in disambiguationRules {
                if rule.cues.contains(where: { combined.contains($0) }) {
                    let boost = rule.cues.contains(where: { categoryText.contains($0) }) ? 0.9 : 0.6
                    genreScores[rule.genre] = max(genreScores[rule.genre] ?? 0, boost)
                }
            }
        }

        // 6. 显式媒介类型提示
        if typeText == "comic" {
            genreScores[.comic] = max(genreScores[.comic] ?? 0, 1.0)
        }

        let hasExplicitFemaleCue = hasRomanticOrientation
            || categoryOnlyFemaleChannelCues.contains(where: { categoryText.contains($0) })
            || femaleChannelCues.contains(where: { combined.contains($0) })
        let hasExplicitMaleCue = maleChannelCues.contains(where: { combined.contains($0) })

        let matches: [TaxonomyMatch] = genreScores
            .map { genre, confidence in
                let resolvedChannel: ContentChannel
                if genre.defaultChannel == .male && hasExplicitFemaleCue && !hasExplicitMaleCue {
                    resolvedChannel = .female
                } else {
                    resolvedChannel = genre.defaultChannel
                }
                return TaxonomyMatch(channel: resolvedChannel, genre: genre, confidence: confidence)
            }
            .sorted {
                if $0.confidence != $1.confidence { return $0.confidence > $1.confidence }
                let leftPrimary = compositePrimaryGenres.contains($0.genre)
                let rightPrimary = compositePrimaryGenres.contains($1.genre)
                if leftPrimary != rightPrimary { return leftPrimary }
                return (standardGenreRank[$0.genre] ?? .max) < (standardGenreRank[$1.genre] ?? .max)
            }

        var channels: [ContentChannel: Double] = channelBoosts
        for match in matches {
            channels[match.channel] = max(channels[match.channel] ?? 0, match.confidence)
        }
        if typeText == "audio" || combined.contains("有声") || combined.contains("听书") || combined.contains("广播剧") {
            channels[.audio] = max(channels[.audio] ?? 0, typeText == "audio" ? 1.0 : 0.7)
        }
        if hasExplicitMaleCue {
            channels[.male] = max(channels[.male] ?? 0, categoryText.contains("男频") || categoryText.contains("男生") ? 1.0 : 0.8)
        }
        if hasExplicitFemaleCue {
            channels[.female] = max(channels[.female] ?? 0, (categoryText.contains("女频") || categoryText.contains("女生") || hasRomanticOrientation) ? 1.0 : 0.8)
        }

        var subtags: [String] = []
        subtags.reserveCapacity(8)
        for orientation in ContentOrientation.allCases where orientations.contains(orientation) {
            subtags.append(subtagName(for: orientation))
        }
        for entry in subtagCatalog where entry.keywords.contains(where: { containsKeyword(combined, keyword: $0) }) {
            if subtags.count >= 8 { break }
            subtags.append(entry.name)
        }

        let result = ContentTaxonomyResult(channels: channels, genres: matches, subtags: subtags, orientations: orientations)
        cacheLock.lock()
        if cache.count >= maxCacheEntries {
            cache.removeAll(keepingCapacity: true)
        }
        cache[cacheKey] = result
        cacheLock.unlock()
        return result
    }

    /// 从已有分类结果映射至旧 11 桶（避免同一候选重复调用 `classify`），同置信度按旧 11 桶声明序决胜。
    static func legacyGenres(from classified: ContentTaxonomyResult) -> [(name: String, confidence: Double)] {
        var bucketScores: [String: Double] = [:]
        for match in classified.genres {
            let bucket = match.genre.legacyBucket
            bucketScores[bucket] = max(bucketScores[bucket] ?? 0, match.confidence)
        }
        return bucketScores
            .map { (name: $0.key, confidence: $0.value) }
            .sorted {
                if $0.confidence != $1.confidence { return $0.confidence > $1.confidence }
                return (legacyBucketRank[$0.name] ?? .max) < (legacyBucketRank[$1.name] ?? .max)
            }
    }

    /// 桥接至旧 11 桶（`BookRecommendationGenre.match`），同桶取最大置信度。
    static func matchLegacyGenres(category: String?, description: String? = nil) -> [(name: String, confidence: Double)] {
        legacyGenres(from: classify(category: category, description: description))
    }
}

/// 书源三维自动分类画像（静态 explore 入口标签 + 运行期产出直方图 + 源指纹）。
struct SourceTaxonomyProfile: Codable, Equatable, Sendable {
    var fingerprint: String = ""
    var staticChannels: [String: Int] = [:]
    var staticGenres: [String: Int] = [:]
    var runtimeChannels: [String: Int] = [:]
    var runtimeGenres: [String: Int] = [:]
    var runtimeMediaTypes: [String: Int] = [:]
    var runtimeSamples: Int = 0

    var dominantChannel: ContentChannel? {
        mergedChannels().max(by: { $0.value < $1.value })?.key
    }

    var dominantGenre: StandardGenre? {
        mergedGenres().max(by: { $0.value < $1.value })?.key
    }

    /// 是否名义为 text 却稳定产出漫画/听书，或跨多媒介产出的「多栖源」。
    var isMultiMedia: Bool {
        let activeMedia = runtimeMediaTypes.filter { $0.value >= 2 }
        return activeMedia.count >= 2
    }

    func matches(channel: ContentChannel) -> Bool {
        if let count = mergedChannels()[channel], count > 0 { return true }
        return false
    }

    func mergedChannels() -> [ContentChannel: Int] {
        var result: [ContentChannel: Int] = [:]
        for (raw, count) in staticChannels {
            if let ch = ContentChannel(rawValue: raw) { result[ch, default: 0] += count }
        }
        for (raw, count) in runtimeChannels {
            if let ch = ContentChannel(rawValue: raw) { result[ch, default: 0] += count }
        }
        return result
    }

    func mergedGenres() -> [StandardGenre: Int] {
        var result: [StandardGenre: Int] = [:]
        for (raw, count) in staticGenres {
            if let genre = StandardGenre(rawValue: raw) { result[genre, default: 0] += count }
        }
        for (raw, count) in runtimeGenres {
            if let genre = StandardGenre(rawValue: raw) { result[genre, default: 0] += count }
        }
        return result
    }

    var compactLabel: String? {
        let ch = dominantChannel?.shortLabel
        let genre = dominantGenre?.rawValue
        if let ch, let genre, ch != genre {
            return "\(ch)/\(genre)"
        }
        return genre ?? ch
    }
}

/// 本机派生书源分类画像存储（`sourceIntelligence.taxonomy.v1`，不入备份与配置转移）。
final class SourceTaxonomyStore: @unchecked Sendable {
    static let shared = SourceTaxonomyStore()
    static let storageKey = "sourceIntelligence.taxonomy.v1"

    struct StaticTitleBatchEntry: Sendable {
        let alias: String
        let fingerprint: String
        let titles: [String]
        let sourceType: String?
    }

    private let box: UserDefaultsCodableBox<[String: SourceTaxonomyProfile]>

    init(defaults: UserDefaults = .standard) {
        self.box = UserDefaultsCodableBox(
            defaults: defaults,
            storageKey: Self.storageKey,
            emptyValue: { [:] },
            isEmpty: { $0.isEmpty }
        )
    }

    func profile(for alias: String) -> SourceTaxonomyProfile? {
        box.read()[alias]
    }

    func allProfiles() -> [String: SourceTaxonomyProfile] {
        box.read()
    }

    /// 静态提取书源 `explore` / `bookWorld` 入口标题写入画像（指纹一致则跳过）。
    func recordStaticTitles(alias: String, fingerprint: String, titles: [String], sourceType: String? = nil) {
        recordStaticTitlesBatch([
            StaticTitleBatchEntry(alias: alias, fingerprint: fingerprint, titles: titles, sourceType: sourceType)
        ])
    }

    /// 批量静态分类写入：在锁外完成规则分类计算，锁内合并后单次落盘，避免逐源写盘引发高频通知。
    @discardableResult
    func recordStaticTitlesBatch(_ entries: [StaticTitleBatchEntry]) -> Bool {
        guard !entries.isEmpty else { return false }
        let existing = box.read()
        var computed: [(alias: String, fingerprint: String, channels: [String: Int], genres: [String: Int])] = []
        computed.reserveCapacity(entries.count)
        for entry in entries {
            let trimmed = entry.alias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !entry.titles.isEmpty else { continue }
            if let current = existing[trimmed],
               !entry.fingerprint.isEmpty,
               current.fingerprint == entry.fingerprint,
               !current.staticChannels.isEmpty {
                continue
            }
            var staticChannels: [String: Int] = [:]
            var staticGenres: [String: Int] = [:]
            for title in entry.titles.prefix(64) {
                let result = ContentTaxonomy.classify(category: title, sourceType: entry.sourceType)
                for channel in result.channels.keys {
                    staticChannels[channel.rawValue, default: 0] += 1
                }
                for match in result.genres.prefix(2) {
                    staticGenres[match.genre.rawValue, default: 0] += 1
                }
            }
            computed.append((trimmed, entry.fingerprint, staticChannels, staticGenres))
        }
        guard !computed.isEmpty else { return false }

        return box.mutate { map in
            var mutated = false
            for item in computed {
                var profile = map[item.alias] ?? SourceTaxonomyProfile()
                if !item.fingerprint.isEmpty,
                   profile.fingerprint == item.fingerprint,
                   !profile.staticChannels.isEmpty {
                    continue
                }
                profile.fingerprint = item.fingerprint
                profile.staticChannels = item.channels
                profile.staticGenres = item.genres
                map[item.alias] = profile
                mutated = true
            }
            return mutated
        }
    }

    /// 运行期搜索/发现产出直方图增量累加（零额外网络请求）。
    func recordRuntimeOutputs(alias: String, entries: [(category: String?, desc: String?, sourceType: String?)]) {
        let trimmed = alias.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !entries.isEmpty else { return }
        recordRuntimeOutputsBatch([trimmed: entries])
    }

    /// 整轮搜索收尾单次批量落盘：锁外分类聚合，锁内合并单次写入 `UserDefaults`。
    func recordRuntimeOutputsBatch(
        _ batch: [String: [(category: String?, desc: String?, sourceType: String?)]]
    ) {
        guard !batch.isEmpty else { return }
        var deltas: [(alias: String, channels: [String: Int], genres: [String: Int], media: [String: Int], samples: Int)] = []
        deltas.reserveCapacity(batch.count)
        for (rawAlias, entries) in batch {
            let trimmed = rawAlias.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !entries.isEmpty else { continue }
            var channels: [String: Int] = [:]
            var genres: [String: Int] = [:]
            var media: [String: Int] = [:]
            var samples = 0
            for item in entries.prefix(20) {
                let result = ContentTaxonomy.classify(category: item.category, description: item.desc, sourceType: item.sourceType)
                for channel in result.channels.keys {
                    channels[channel.rawValue, default: 0] += 1
                }
                if let topGenre = result.genres.first?.genre {
                    genres[topGenre.rawValue, default: 0] += 1
                }
                let normalizedMedia = (item.sourceType ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !normalizedMedia.isEmpty {
                    media[normalizedMedia, default: 0] += 1
                }
                samples += 1
            }
            if samples > 0 {
                deltas.append((trimmed, channels, genres, media, samples))
            }
        }
        guard !deltas.isEmpty else { return }

        box.mutate { map in
            for delta in deltas {
                var profile = map[delta.alias] ?? SourceTaxonomyProfile()
                for (k, v) in delta.channels { profile.runtimeChannels[k, default: 0] += v }
                for (k, v) in delta.genres { profile.runtimeGenres[k, default: 0] += v }
                for (k, v) in delta.media { profile.runtimeMediaTypes[k, default: 0] += v }
                profile.runtimeSamples += delta.samples
                map[delta.alias] = profile
            }
            return true
        }
    }

    func invalidateIfFingerprintChanged(alias: String, fingerprint: String) {
        box.mutate { map in
            guard var profile = map[alias], !profile.fingerprint.isEmpty, profile.fingerprint != fingerprint else {
                return false
            }
            profile.fingerprint = fingerprint
            profile.staticChannels.removeAll()
            profile.staticGenres.removeAll()
            map[alias] = profile
            return true
        }
    }

    func reset(aliases: some Sequence<String>) {
        let targets = Array(aliases)
        guard !targets.isEmpty else { return }
        box.mutate { map in
            let before = map.count
            for alias in targets { map[alias] = nil }
            return map.count != before
        }
    }

    func clearAll() {
        box.clear()
    }
}
