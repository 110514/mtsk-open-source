# TTS 架构与开发规范

> 状态基线：2026-12-31。当前 `main` 为 `bd08224`（已合入 PR-01~PR-23 / #263）；PR-24~PR-31（#264~#271）仍是**叠放候选分支**，尚未进入 `main`，待评审、原生 CI 全绿并按顺序合入后再转正。本文只登记已存在组件/候选实现与已实际运行的证据，不把计划项、候选分支文件存在或未验证场景写成已实现/已通过。

## 1. 分层与单向依赖

```
界面入口（设置页 / 阅读页 / 本地朗读 / 控制条 / CarPlay）
        │  只发意图、收集草稿、展示状态
        ▼
配置层 TTSProfileStore（配置列表/活动配置/迁移/凭据写入）
        │  bindSessionSync 回调（一次完整提交的最终快照）
        ▼
会话层 ReadAloudSessionStore（唯一播放/预取/进度/恢复状态机）
        │  注入 providerFactory / playbackController / profilesProvider
        ▼
协调与合成 ReadAloudCoordinator / TTSProviderFactory / 各 Provider / TTSHTTPTransport
        ▼
播放器 AudioPlaybackController（系统语音 / 单段文件 / 连续队列）
        └─ 媒体竞争与锁屏 PlaybackOwnership + NowPlayingRatePolicy
```

规则：

- 配置层不持有会话，也不回退 `.shared`；应用装配在 `DependencyContainer.configureReadAloudSession` 调用 `TTSProfileStore.shared.bindSessionSync { [weak session] ... }` 绑定一次并立即应用当前完整快照。
- 会话中的播放/配置状态机保持单一事实来源；配置变更只经 `ReadAloudSessionStore.applyProfileSnapshot` / `applySettingsCommit` 进入 `switchProfile` 唯一出口。
- `HTTPTTSProvider.swift` 中大声朗读源 `java.webSocket` / `loginCheckJs` 出声链路不可改动；改动该文件必须真机验证“大声朗读”。
- 语音服务 Pro 权益判定（`SpeechAccessPolicy` / `PremiumGate`）不得在重构中放宽或删除。

## 2. 已落地与叠放候选组件及职责

状态口径：

- **已合入 `main`（截至 `bd08224` / #263）**：配置存储基础（凭据先写失败不切换、未知条目/损坏原文保留、旧键迁移）、会话单一状态机与私有协作者（`OfficialQuotaBilling` / `SleepTimerPolicy` / `BackgroundGapSustainPolicy` / 恢复写入链 / 单一预取判断函数）、Provider 环境显式注入与 HTTP 传输统一、`ListeningSpeed` 7 档、预取/恢复/生命周期/配置观测基线测试。
- **叠放候选（PR-24~PR-30 = #264~#270，未合入 `main`，待验证）**：倍速唯一设置入口 `setPlaybackRate`（#264）、设置提交边界 `SessionSyncSnapshot`/`applySettingsCommit`（#265）、`selectProfile(publishSessionSync:)` 静默写回（#266）、配置层去掉会话持有改 `bindSessionSync`（#267）、真实播放器命令序列测试（#268，纯测试）、队列速率/起播辅助去重（#269）、旧持有者退出音频会话校验与接管/锁屏命令回归（#270）。
- **文档 PR-31（#271）**：随前置候选按顺序合入后，再把本文的候选标注转为已合入；在此之前本文不把候选能力写成 `main` 现状。

| 组件 | 位置 | 已落地职责与约束 |
| --- | --- | --- |
| 配置存储 | [TTSProfileStore](../mtsk/Core/Speech/TTSProfileStore.swift) | 持久化配置/活动配置/未知条目与损坏备份；凭据先写成功再发布。叠放候选（#265/#267）新增：`SettingsDraft` 提交返回 `SessionSyncSnapshot`（最终有效配置 + 可用配置列表 + 强制刷新标记 + 可选迁移倍速），`bindSessionSync` 为唯一提交发布出口、不持有会话、无 `(session ?? .shared)` 回退（主干现状仍为 PR-23 之前的直接持有/回退） |
| 会话状态机 | [ReadAloudSessionStore](../mtsk/Core/Speech/ReadAloudSessionStore.swift) | 章节/分段/播放/预取/恢复写入/配额/睡眠定时/后台保活；私有协作者 `OfficialQuotaBilling`、`SleepTimerPolicy`、`BackgroundGapSustainPolicy`、`ResumeWriteChain` 等只在同文件收敛。叠放候选新增：`setPlaybackRate` 倍速唯一入口（同值短路，#264）、`applyProfileSnapshot`/`applySettingsCommit` 协调倍速与最终快照（#265/#267）、旧持有者退出按所有权校验音频会话（#270） |
| 倍速档位 | [ListeningSpeed](../mtsk/Core/Speech/ListeningSpeed.swift) | 7 档统一档位（0.5–2.0）；设置页、阅读页、本地朗读、控制条、CarPlay 共用 |
| 会话协调/合成 | [ReadAloudCoordinator](../mtsk/Core/Speech/ReadAloudCoordinator.swift)、[TTSProviderFactory](../mtsk/Core/Speech/TTSProviderFactory.swift) | 产线构造经工厂显式注入 `AppEnvironment`；HTTP 请求统一走 [TTSHTTPTransport](../mtsk/Core/Speech/Providers/TTSHTTPTransport.swift) 并共用响应校验 |
| 播放器 | [AudioPlaybackController](../mtsk/Core/Speech/AudioPlaybackController.swift) | 系统语音 / 单段文件 / 连续队列；队列恢复确认与意外暂停恢复策略保持独立纯策略类型。叠放候选（#269）新增 `configureQueueRate` / `startQueuePlayback` 收敛重复速率/起播片段；真实命令序列基线见候选测试 #268 |
| 播放所有权 | [PlaybackOwnership](../mtsk/Core/Speech/PlaybackOwnership.swift) | 唯一占用与远程命令裁决点；当前持有者优先，无人占用时保留朗读接收播放命令；旧持有者释放不撤销新持有者。叠放候选（#270）修正朗读停止/结束路径：仅在仍为持有者/无人占用时关闭共享音频会话 |
| 锁屏展示 | [AudioPlaybackController](../mtsk/Core/Speech/AudioPlaybackController.swift) 的 `updateNowPlaying`、`NowPlayingRatePolicy` | `NowPlayingRatePolicy.rate` 在播放意图或实际出声任一为真时保持当前速率；会话 `updateNowPlaying` / `clearNowPlaying` 均带当前播放方校验，旧回调不覆盖新展示 |
| 预取与队列 | `ReadAloudSessionStore` 内 `readyAudioRejection(...)` 单一判断函数 | 代际 + 段标识 + 预期缓存键三重核对收口；下一章正文/音频预取迟到结果不播出 |
| 恢复与续播 | `ReadAloudSessionStore` 内恢复快照/串行写入链 | 停止不覆盖更新的阅读位置；全量重置不新增保存；debounce 等待保存与同步两段完成 |
| 语音包导入 | [VoicePack](../mtsk/Core/Speech/VoicePack) 与 `VoicePackImportCoordinator` | 保留 Unknown/损坏条目与凭据隔离；导入/替换后只经配置提交发布 |
| 实时活动 | 无（基线 `bd08224` 已删除 `ListeningActivityController` / ActivityKit 路径） | 当前没有实时活动生产组件；不登记、不假设存在。锁屏/控制中心展示由系统 `MPNowPlayingInfoCenter` 与 `PlaybackOwnership` 承担 |

## 3. 公共复用清单

| 需求 | 复用入口 | 使用边界 |
| --- | --- | --- |
| 配置提交与同步边界 | `TTSProfileStore.SessionSyncSnapshot`、`bindSessionSync`、`applyProfileSnapshot`、`applySettingsCommit` | 一次完整提交只发布一次最终快照；凭据写入失败不发布；不要订阅列表/活动标识/中间字段驱动重播 |
| 倍速 | `ReadAloudSessionStore.setPlaybackRate(_:)`、`ListeningSpeed` | 同值短路；文件播放直接 `setRate`，系统语音按当前句与暂停意图重建；视图不直接写 `playbackRate` |
| 播放命令与状态 | `AudioPlaybackControlling`、`RecordingPlaybackController`（测试替身） | 会话只依赖协议；测试用注入控制器，不启动真实系统语音/音频会话时使用替身 |
| 队列策略 | `QueueUnexpectedPauseRecoveryPolicy`、`QueueRecoveryConfirmationPolicy`、`NowPlayingRatePolicy` | 纯策略独立单测覆盖；控制器只负责接线，不在策略外复制判定 |
| 播放所有权 | `PlaybackOwnership.Claim` / `claim` / `release` / `registerRemoteCommands` / `acceptsRemoteCommands` / `releaseAndDeactivateSession` | 各播放方持有自己的 claim；退出/清理必须按当前持有者校验；测试注入独立 `NotificationCenter` |
| 系统语音目录与朗读 | `SystemSpeechVoiceCatalog`、`AVSpeechSynthesizer` 代际门 | 非主线程回调经代际快照过滤；迟到回调不得推进/改动状态 |
| 测试夹具 | `TTSRefactorFixtures`、`ControlledTTSProvider`、`ControlledChapterSource`、`RecordingPlaybackController` | 期望值来自固定虚构样例（`BookA`、静音 WAV），不依赖真实网络/凭据/设备语音目录 |

## 4. 开发与验证规范

- 一个 PR 只做一件事（对应手册一个编号）；测试与生产重构分开；单文件有效改动 < 200 行，测试 PR < 300 行；不夹带无关重构。
- 推送后自主循环检查该 PR 的评审与 CI：读评论原文修正、同类全扫、修复同步到叠放的后继分支；CI 红读 job 日志定位修复；循环到无新评审且 CI 全绿再继续下一批（用户 2026-12-31 20:41 约定）。
- 本地静态检查（Windows）至少执行：`git diff --check`、`tools/check_collaboration.py --base <base>`、`tools/check_module_boundaries.py --base <base>`、`tools/check_merge_regressions.py --base <base>`、`tools/check_theme_boundaries.py --base <base>`、`swiftc -parse` 改动文件、`tools/check_pr_body.py --file <body>`。
- 单测以 GitHub Actions `iOS unit tests` 为准（Windows 不能运行 iOS 模拟器）；PR `PR quality` 为静态门禁。
- 真机要求：改动 `HTTPTTSProvider.swift` / 大声朗读 / 恢复续播 / 睡眠定时等出声链路时，按对应批次约定真机验证并回填证据；只加测试或等价内部整理按约定免真机。
- 实时活动：当前无该组件；若未来重新引入，更新/结束必须经应用装配传入并保留系统版本判断、当前持有者校验与测试实例不发布真实活动。

## 5. 验收记录（M01 / A01 / S01 / E02）

> 口径：只记录截至 2026-12-31 已实际运行或已归档的证据；**单测文件存在不等于测试通过**；叠放候选在各自原生 CI 结果回填前一律标注“候选待验证”，不写成已通过。准确 SHA / CI run / 日志链接在候选原生执行完成后回填；未重跑/未覆盖的场景明确标注，不把 CI 单测等同于真机验收。

| 验收项 | 已归档证据 | 结论 / 未覆盖说明 |
| --- | --- | --- |
| M01 朗读、听书与视频 | 已合入基线：`ReadAloudPositionChoiceTests`、`OfficialTTSFallbackTests`、`ReadAloudSessionBaselineTests`、`ReadAloudSessionRecoveryTests`、`ReadAloudSessionPrefetchQueueTests`、`ReadAloudSessionLifecycleTests`、`ReadAloudSessionResumeWriteTests`（主干单测）。真机续播证据：[PR #255 comment 8245729321](https://github.com/cloudmantou/mtsk-open-source/pull/255#issuecomment-8245729321)；真机睡眠定时/锁屏证据：[PR #257 comment 8251413082](https://github.com/cloudmantou/mtsk-open-source/pull/257#issuecomment-8251413082)。叠放候选待验证：PR-28 `AudioPlaybackControllerCommandSequenceTests`（#268）、PR-30 `ReadAloudSessionInjectionTests` 新增接管/锁屏命令用例（#270），原生 CI 执行结果回填前不作已通过结论 | 真机证据均为 **SelfSigned** 构建范围：#255 未实测删书/全量重置、长时后台杀进程；#257 未实测官方额度、固定 15/30/60 分钟及后台间隙保活；音视频接管真机复测未在本轮重跑。候选测试 #268/#270 当前仍叠放未合入，最终结果以各自 head 的原生 CI 为准 |
| A01 应用、导航、生命周期 | 既有 `AutoResumeLastReadingPolicyTests`、`AppLaunchDiscoverSmokeTests` 等基线；叠放候选 #267 在 `DependencyContainer.configureReadAloudSession` 末尾绑定配置提交回调（待全链合入后生效，候选验证以 #267 head 原生 CI 为准） | 未新增 UI 测试；冷启动/挂起恢复的 TTS 专项端到端仅由既有 CI 单测与历史手工证据支撑，本轮未重跑真机启动场景 |
| S01 设置与备份 | 已合入基线：`LegacySpeechBackupRestoreTests`、`TTSProfileStoreUnknownKindTests`、`TTSConfigCommitObservationTests`（#263 观测基线）、`ReadAloudSessionRecoveryTests`（配置降级写回）。叠放候选待验证：PR-27 `TTSProfileStoreBindingTests`（#267）、PR-24~26 倍速/提交边界相关用例（#264~#266）原生 CI 结果回填前不作已通过结论 | 缺键/旧键/未知条目/损坏备份/迁移倍速已有基线单测；候选分支的绑定与提交边界用例以各自 head 原生 CI 为准；恢复备份后真机冷启动未在本轮重跑 |
| E02 权益和系统扩展 | 已合入基线：`OfficialTTSFallbackTests`、`PremiumGate` / `SpeechAccessPolicy` 既有测试、`TTSConfigCommitObservationTests` 显式注入 Pro gate 的用例（#263） | 权益判定未被本次重构触碰；StoreKit 未决/允许/拒绝/降级/恢复与小组件扩展内容一致性沿用既有基线，本轮未重跑真机 StoreKit 流程 |

## 6. 遗留项与待决

- 候选转正与证据回填：PR-24~PR-31 尚未合入 `main`；在全链按顺序合入前需回填 #264~#271 各自最新 head 的原生 CI run 链接、确切 SHA 与结论，并把“叠放候选”标注改为已合入；在此之前本表候选项一律按待验证对待。
- 播放器仍有 `AudioPlaybackController.handleQueueItemPlaybackStalled` 内联 `playImmediately`（该路径原本不重设 `defaultRate`，PR-29 保守未改），如需统一可在确认行为后单独评估。
- 实时活动组件已被 #249 删除；本文不登记相关组件，若产品恢复该功能需单独立项并重新验收 T10 的实时活动场景。
- M01/A01/S01/E02 中标注“本轮未重跑”的真机场景（音视频接管、冷启动恢复、备份恢复后重启、StoreKit 全流程）应由后续真机回归批次补录证据。
- `ListeningActivityController.swift` 等文档旧链接在本仓库已无对应文件，后续引用以源码实际路径为准。
