# iOS原生UI与动画开发规范

[App整体架构与开发规范](App整体架构与开发规范.md) · [公共组件与服务复用清单](公共组件与服务复用清单.md) · [全项目模块化重构计划](全项目模块化重构计划.md) · [测试与回归验证规范](测试与回归验证规范.md)

## 1. 选型方法

优先使用 iOS 系统交互和项目对系统能力的已有封装。先检查最低支持版本、控件语义、返回路径与主题差异。已有封装满足要求时直接调用，缺少可复用的参数时就地扩展。只有具体交互无法表达时才编写定制视图或转场。不要为视觉统一而把各主题改成相同布局。

工程的主应用最低系统版本为 iOS 15。新 API 的可用性分支集中放在公共组件中，低版本保留相同操作和状态反馈。新增 SDK 依赖时同时核查工程配置与构建工具链。本文以仓库现有实现为依据，不承诺各系统运行结果。

| 场景 | 首选方案 | 保留定制的条件 |
| --- | --- | --- |
| 导航、返回 | 原生导航、`NavigationLink`，检查 [UnifiedNavigation](../mtsk/Presentation/DesignSystem/UnifiedNavigation.swift)、[NavigationBackGesture](../mtsk/Presentation/Shared/NavigationBackGesture.swift) | 抽屉、交互式目录和阅读器退出有明确的手势优先级；保留兼容层 |
| 标准设置、表单、列表 | `Form`、`List`、`Section`、`Toggle`、`Picker`、`ColorPicker` | 编辑器需要分区预览等特殊布局时复用控件语义 |
| 菜单与确认 | `Menu`、`contextMenu`、`alert`、`confirmationDialog` | 复杂确认页需要预览或逐项选择。按钮文案明确动作和后果 |
| 面板、弹窗 | `sheet`、`fullScreenCover`，系统支持时使用合适的高度控制 | 阅读器已有多层菜单、返回和手势退场逻辑，先检查 [ReaderPanelShell](../mtsk/Presentation/Reader/ReaderPanelShell.swift) |
| 搜索、长列表 | `searchable`、`List` 或已有搜索栏 | 大目录和站点列表需保留滚动定位、复用与性能特征，检查 [CatalogChapterTableView](../mtsk/Presentation/Shared/CatalogChapterTableView.swift)、[SiteManagerTableView](../mtsk/Presentation/Sources/SiteManagerTableView.swift) |
| 文件、分享、系统选取 | `fileImporter`、`fileExporter`、[SystemSharePresenter](../mtsk/Presentation/Me/SystemSharePresenter.swift) | 格式识别与校验交给文件模块。保留 iPad 锚点、取消和权限处理 |
| 翻页、播放 | 沿用 UIKit 的 `UIPageViewController`、系统滚动和既有音视频表面 | 仿真卷页需要正反面，微光、纸页等用专门图层效果。保留核心排版、进度和选择行为 |

### 宽度、文字和触控

依据 [Apple 布局指南](https://developer.apple.com/design/human-interface-guidelines/layout)，让内容适应可用空间、安全区与文字尺寸。下列数值是本项目的布局选择。

- 分组设置页使用 `appSettingsSurface()`，最大宽度 760 pt。详情、目录和阅读面板内容使用 `appReadableWidth()`，默认最大宽度 720 pt。内容居中时，主题画布和底栏背景仍可铺满窗口。透明首页沿用透明底，iOS 16 继续使用现有背景兼容入口。
- 搜索和发现的书名独占一行区域，来源和书架状态排在下方。列表保持懒加载，列数随宽度及字号调整。书架正文测量、真实行和编辑预览共用列宽。书封按用户的每行数量优先缩减间隙，空间不足时临时减列，恢复宽度后按原偏好显示。
- 标题和数值优先尝试横排。`AppAdaptivePair` 在 iOS 16 起用 `ViewThatFits` 检查可用宽度，辅助字号改为上下排列。iOS 15 按窗口和字号回退。候选布局只放标签或已绑定动作的按钮，输入框和异步任务保持单一实例。
- 顶栏按两侧操作区的实际宽度给标题留位。自绘按钮优先在标签内给出至少 44 × 44 pt 的触控区域。图表等密集交互应同时提供等价的列表入口。避免把次级操作的手势嵌在整行按钮中。
- 复查时覆盖 320 pt 窄屏、常规手机横竖屏、平板分屏、辅助字号、长英文和 VoiceOver。逐主题检查搜索详情和来源选择、书架预览、阅读面板、目录首章、媒体控件和贡献者每日列表。检查滚动和返回后的位置、单次操作与转场。

实现参考了 [NetNewsWire](https://github.com/Ranchero-Software/NetNewsWire) 的 UIKit 列表按可用宽度测量文字，以及 [IceCubesApp](https://github.com/Dimillian/IceCubesApp) 的 SwiftUI 行适配。前者采用 MIT 许可，后者采用 AGPL-3.0 许可。结合 [NetNewsWire 发布记录](https://github.com/Ranchero-Software/NetNewsWire/releases) 和 [IceCubesApp 分屏反馈](https://github.com/Dimillian/IceCubesApp/issues/1059)，验收时需要检查缩放窗口后的阅读位置和控件可达性。本项目沿用 SwiftUI 和已有的 UIKit 排版实现，未引入这两个项目的源码或依赖。

## 2. 玻璃与可读性

[AppGlass](../mtsk/Presentation/DesignSystem/AppGlass.swift) 提供 `appGlass(in:tint:fallback:interactive:)` 和 `AppGlassGroup`。当前实现通过版本判断在 iOS 26 及以上调用系统玻璃，较低版本使用传入的底色或系统材质。P0 扫描发现直接调用 `.appGlass(` 的文件包括 [DiscoverSourcePickerView](../mtsk/Presentation/Discover/DiscoverSourcePickerView.swift)、[LocalComicReaderView](../mtsk/Presentation/LocalBooks/LocalComicReaderView.swift) 和 [ReaderReturnToSpeechCapsule](../mtsk/Presentation/Reader/ReaderReturnToSpeechCapsule.swift)。直接命中数不能代表全部系统材质用量。

- 操作浮层、悬浮按钮、工具条可按主题选用玻璃。系统导航栏已经管理材质时先检查真实效果，避免叠加两层背景。只有可交互元素才启用交互效果。
- 多个相邻玻璃按钮需要视觉组合时检查 `AppGlassGroup`。形状、点击区域、间距和无障碍名称分别验收。没有按钮的空位不应保留。
- 正文、纸张、反面截图及其他必须遮挡内容的表面保持不透明。图片未加载或从图片主题切到纯色时仍有有效底色。封面动画、阅读正文和菜单背景各自承担不同职责。
- 降低透明度时检查真实背景对比度。[AppAccessibility](../mtsk/Presentation/DesignSystem/AppAccessibility.swift) 的 `appBlurBackground` 有显式实色回退，不能据此认定 `appGlass` 的每个分支都已处理该设置。透明度不足时在公共层补足回退，保留主题色和文字可读性。

## 3. 动画、手势和可访问性

### 普通页面

根页面通过 `RootNavigationCoordinator` 推入目的地。iOS 17 起直接把可选的 `AppRoute` 绑定到 `navigationDestination(item:)`，避免在视图更新时重新构造布尔绑定。iOS 16 保留路径驱动的栈，iOS 15 保留兼容链接。调整根路由时，检查滚动设置后进入「关于我们」、打开搜索后返回原标签、连续切换发现和书架，以及详情页返回后再次进入。

使用 [AppMotion](../mtsk/App/AppMotion.swift) 的 `navigation`、`interactiveNavigation`、`panel`、`overlay`、`drawer` 等语义入口。优先让系统负责导航、菜单、键盘和弹窗动画。明确每次转场唯一的状态驱动方，避免给同一状态叠加隐式动画和多次 `withAnimation`。页面重排本身不应被当作新一次用户操作。

使用 `AppHaptics` 检查应用反馈设置，临界点已反馈的手势在松手时避免重复触发。语音公告、对比度和触控范围复用 [AppAccessibility](../mtsk/Presentation/DesignSystem/AppAccessibility.swift)。交互区以至少 44 × 44 pt 为设计目标，小图标可外扩热区，检查相邻热区不会互相抢占。

首页抽屉与推挤页面：抽屉表面材质只在 [DrawerSidebar](../mtsk/Presentation/Root/DrawerSidebar.swift) 的 `drawerSurfaceBackground(_:)` 按主题声明（经典实底、纸墨墨色渐变、灯下 / 夜阑液态玻璃）；[InkDrawerPushEffect](../mtsk/Presentation/DesignSystem/InkPaperSkin.swift) 的页面投影必须经 `DrawerLeadingEdgeShadowClip` 裁掉朝向抽屉的一侧（局部 `x < 0`），否则投影会垫在玻璃抽屉右缘下方，透出来就是一条黑色接缝线。抽屉下方必须是固定的纸面 / 山水底图，不要在抽屉内部加不透明遮罩去盖接缝。

### 阅读器翻页与辅助功能

阅读器的轻点和原生翻页手势由 [MTSKReadPageContainer](../mtsk/Presentation/Reader/Engine/MTSKReadPageContainer.swift) 协调。系统开启减弱动态效果时，容器会关闭原生翻页拖动并接入无动画替代手势。验证时分别检查轻点动画设置、系统开关和实际拖动。以下是需要实测的交互与视觉目标。

显式请求无动画、应用非活动、连续滚动和媒体专用阅读器按各自路径验证。不要把轻点开关扩展为全局禁止拖动。降级后仍需保留单次翻页、回拖取消、跨章、选词和边缘退出能力。

- 在转场开始时确定来源、目标和方向，完成或取消后复位位移、阴影、遮罩、透明度和临时视图。旋转、分屏和系统开关变化时检查目标页与阅读锚点。
- 仿真允许背面淡化镜像，不能透出下一页正向文字。微光允许接缝局部过渡，禁止整页两组正文半透明叠加。连续滚动保持背景连续。
- 同一手势同时涉及系统边缘返回、自定义方向、光标拖动或正文翻页时，先测试现有优先级。避免互相等待失败。移除动画仍要完成业务回调和状态清理。

## 4. 界面交付清单

- [ ] 记录机型、系统版本、横竖屏、窗口尺寸、主题、字体大小以及实际安装方式。核对最低可用版本的回退和支持原生玻璃的版本。
- [ ] 深浅色、大字号、窄屏、iPad 分屏下，标题、按钮和键盘不遮挡关键操作。只显示图标的按钮仍有明确的无障碍名称。
- [ ] 逐项检查降低透明度、增强对比度、VoiceOver 和减弱动态效果。确认辅助功能变更不修改阅读偏好。
- [ ] 对照正常完成、取消、连续操作、后台恢复。视觉证据使用同书、同页和同条件，记录有意保留的设计差异；没有实测则标为待验证。
